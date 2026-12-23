import SwiftUI
import AppKit
import ApplicationServices
import Carbon
import ServiceManagement

@main
struct ABarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}

/// 持有菜单栏分隔项和入口。刷新、拖放和临时展示串行执行，避免跨挂起点使用过期的图标位置。
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let defaults = UserDefaults.standard
    private let interaction = StatusInteraction()
    private let tray = TrayPanel()
    private var anchor: NSStatusItem!
    private var divider: NSStatusItem!
    private var snapshot: BarSnapshot?
    private var presented: BarSnapshot?
    private var permissionWindow: NSWindow?
    private var lastPermissions: Permissions?
    private var work: Task<Void, Never>?
    private var pending: [() async -> Void] = []
    private var timer: Timer?
    private var globalMonitor: Any?
    private var keyMonitor: Any?
    private var keyHandler: EventHandlerRef?
    private var shortcut: EventHotKeyRef?
    private var wantsPanel = false
    private var inMenu = false
    private var failures = 0
    private var blocked = Set<CGWindowID>()
    private var paused = false
    private var order = [String]()
    private var pins = [String]()
    private var columns = 5
    private var note: String?
    private let expandedLength: CGFloat = 10_000

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        order = defaults.stringArray(forKey: "trayOrder") ?? []
        pins = defaults.stringArray(forKey: "pins") ?? []
        paused = defaults.bool(forKey: "paused")
        let width = defaults.integer(forKey: "columns")
        if (3...8).contains(width) { columns = width }
        anchor = statusItem("ABar.Entry", position: 0, length: NSStatusItem.squareLength)
        let icon = NSImage(named: "MenuBarTemplate")
            ?? NSImage(systemSymbolName: "chevron.down.circle.fill", accessibilityDescription: "ABar")
        icon?.size = NSSize(width: 16, height: 16)
        icon?.isTemplate = true
        icon?.accessibilityDescription = "ABar"
        anchor.button?.image = icon
        anchor.button?.toolTip = "ABar · 点按展开，右键设置"
        anchor.button?.target = self
        anchor.button?.action = #selector(toggle)
        anchor.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        divider = statusItem("ABar.Divider", position: 1, length: 1)
        divider.button?.isEnabled = false
        tray.onSave = { [weak self] pinned, hidden in self?.save(pinned: pinned, hidden: hidden) }
        tray.onClick = { [weak self] item, right, point, view in
            self?.open(item, right: right, at: point, from: view)
        }
        tray.onOptions = { [weak self] sender in self?.options(sender) }
        registerShortcut()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.inMenu, self.tray.isVisible, event.keyCode == kVK_Escape else { return event }
            self.dismiss()
            return nil
        }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        if #available(macOS 27, *) {
            alert("当前系统暂不支持图标移动", "ABar 的菜单栏布局适用于 macOS 15 和 26，已保持所有图标原样显示。")
        } else {
            refresh()
        }
    }

    private func statusItem(_ name: String, position: Int, length: CGFloat) -> NSStatusItem {
        let key = "NSStatusItem Preferred Position " + name
        if defaults.object(forKey: key) == nil { defaults.set(position, forKey: key) }
        let item = NSStatusBar.system.statusItem(withLength: length)
        item.autosaveName = name
        item.isVisible = true
        return item
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        work?.cancel()
        dismiss()
        divider.length = 1
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let shortcut { UnregisterEventHotKey(shortcut) }
        if let keyHandler { RemoveEventHandler(keyHandler) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !tray.isVisible { togglePanel() }
        return true
    }

    private func registerShortcut() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: OSType(kEventHotKeyPressed))
        guard InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in delegate.togglePanel() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &keyHandler) == noErr else { return }
        let id = EventHotKeyID(signature: OSType(0x41424152), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_B), UInt32(controlKey | optionKey | cmdKey), id,
                            GetApplicationEventTarget(), 0, &shortcut)
    }

    @objc private func toggle(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent, interaction.isMoveEvent(event) { return }
        if NSApp.currentEvent?.type == .rightMouseUp { options(sender) } else { togglePanel() }
    }

    private func togglePanel() {
        if wantsPanel { dismiss(); return }
        if #available(macOS 27, *) { options(anchor.button); return }
        guard checkPermissions(bringForward: true) else { return }
        if paused { options(anchor.button); return }
        wantsPanel = true
        note = nil
        refresh()
    }

    private func dismiss() {
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        wantsPanel = false
        presented = nil
        tray.close()
    }

    private func refresh() {
        if #available(macOS 27, *) { return }
        guard checkPermissions() else { return }
        guard !paused, !inMenu, work == nil, !tray.hasChanges, !tray.tracking, NSEvent.pressedMouseButtons == 0 else { return }
        let presentation = NSApp.currentSystemPresentationOptions
        if !wantsPanel && (presentation.contains(.hideMenuBar) || presentation.contains(.autoHideMenuBar)),
           let window = anchor.button?.window, !NSScreen.screens.contains(where: { $0.frame.contains(window.frame) }) {
            return
        }
        perform { [weak self] in await self?.update() }
    }

    private func readBar() async -> BarSnapshot? {
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled, checkPermissions() else { return nil }
            if let bar = await interaction.windows.snapshot(anchor: anchor, divider: divider) {
                guard !Task.isCancelled, checkPermissions() else { return nil }
                return bar
            }
        }
        return nil
    }

    private func update() async {
        guard let current = await readBar(), !Task.isCancelled else {
            if !Task.isCancelled, !tray.tracking, !tray.hasChanges { layoutUnavailable() }
            return
        }
        guard !paused, !tray.tracking, !tray.hasChanges, !inMenu else { return }
        if divider.length != expandedLength {
            // 有些应用在离屏后停止绘制，先保存仍在菜单栏中的图标。
            await refreshImages(current, beforeHiding: true)
            guard !Task.isCancelled, !paused, !tray.tracking, !inMenu, checkPermissions() else { return }
            divider.length = expandedLength
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled, let collapsed = await readBar(),
                  collapsed.divider.frame.width > 2000,
                  current.items.allSatisfy({ old in collapsed.items.contains { $0.id == old.id } }) else {
                if !Task.isCancelled { layoutUnavailable() }
                return
            }
            snapshot = collapsed
        } else {
            snapshot = current
        }
        guard let bar = snapshot, bar.hasVisibleAnchor else {
            layoutUnavailable()
            return
        }
        failures = 0
        blocked.formIntersection(bar.items.map(\.id))
        // 分隔项和入口相邻，所有常驻图标都在入口右侧。
        let misplaced = bar.items.filter {
            let beforeEntry = $0.pinned && $0.window.frame.midX < bar.anchor.frame.midX
            return ($0.pinned != pins.contains($0.key) || beforeEntry) && !blocked.contains($0.id)
        }
        if !misplaced.isEmpty && !tray.isVisible && !tray.tracking {
            tray.removeShields()
            presented = nil
            var state = bar
            for item in misplaced {
                guard !Task.isCancelled, !paused, !tray.tracking, !inMenu,
                      NSEvent.pressedMouseButtons == 0 else { return }
                let success: Bool
                if let index = pins.firstIndex(of: item.key) {
                    let placed = state.items.filter { $0.pinned && $0.window.frame.midX > state.anchor.frame.midX }
                    let next = pins.dropFirst(index + 1).compactMap { key in placed.first { $0.key == key } }.first
                    let neighbor = next?.window ?? placed.last?.window ?? state.anchor
                    success = await interaction.move(item, nextTo: neighbor, after: next == nil)
                } else {
                    success = await interaction.move(item, nextTo: state.divider, after: false)
                }
                if !success { blocked.insert(item.id) }
                guard !Task.isCancelled, let updated = await readBar() else { return }
                state = updated
            }
            snapshot = state
        }
        guard let latest = snapshot, !Task.isCancelled, !tray.tracking, !tray.hasChanges else { return }
        guard latest.hasVisibleAnchor else {
            layoutUnavailable()
            return
        }
        // 打开菜单会临时移动实际窗口，面板顺序只跟随用户拖放和新图标加入。
        let additions = latest.items.filter { !$0.pinned && !order.contains($0.key) }.map(\.key)
        if !additions.isEmpty {
            order += additions
            defaults.set(order, forKey: "trayOrder")
        }
        if wantsPanel {
            if presented != latest { display(latest) }
            await refreshImages(latest)
        }
    }

    private func layoutUnavailable() {
        divider.length = 1
        snapshot = nil
        failures += 1
        if failures >= 3 || wantsPanel {
            dismiss()
            paused = true
            alert("已暂停收纳并恢复菜单栏", "无法确认分隔项或入口的位置。请退出其他菜单栏管理器，检查菜单栏是否可见，再右键点击 ABar 选择“恢复收纳”。")
        }
    }

    private func orderedHidden(_ bar: BarSnapshot) -> [BarItem] {
        bar.items.filter { !$0.pinned }.sorted {
            (order.firstIndex(of: $0.key) ?? Int.max) < (order.firstIndex(of: $1.key) ?? Int.max)
        }
    }

    private func display(_ bar: BarSnapshot) {
        guard wantsPanel, !tray.tracking, checkPermissions() else { return }
        let rect = bar.anchor.frame.flippedBetweenScreens
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(rect) }) else { return }
        presented = bar
        tray.present(anchor: rect, screen: screen, pinned: bar.items.filter(\.pinned),
                     hidden: orderedHidden(bar), columns: columns, message: note)
        if globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
                [weak self] event in
                guard let self, !self.inMenu, !self.tray.tracking, !self.interaction.isMoveEvent(event) else { return }
                self.dismiss()
            }
        }
    }

    private func refreshImages(_ bar: BarSnapshot, beforeHiding: Bool = false) async {
        guard checkPermissions() else { return }
        let windows = bar.items.filter { !$0.isWiFi }.map(\.window)
        let worker = Task.detached(priority: .utility) { IconCapture.images(windows) }
        let images = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, beforeHiding || wantsPanel, !tray.tracking, checkPermissions() else { return }
        var result = [CGWindowID: NSImage]()
        for item in bar.items where !item.isWiFi {
            guard interaction.windows.frame(item.id)?.size == item.window.frame.size else { continue }
            let size = item.window.frame.size
            if let image = images[item.id],
               abs(CGFloat(image.width) * size.height - CGFloat(image.height) * size.width) <= 2 * max(size.width, size.height) {
                result[item.id] = NSImage(cgImage: image, size: item.window.frame.size)
            } else if item.window.frame.width <= TrayLayout.step {
                result[item.id] = tray.original(for: item)
            }
        }
        tray.images = result
    }

    private func perform(_ operation: @escaping () async -> Void) {
        pending.append(operation)
        guard work == nil else { return }
        work = Task { [weak self] in
            guard let self else { return }
            defer { work = nil }
            while !pending.isEmpty && !Task.isCancelled && !paused && checkPermissions() {
                let next = pending.removeFirst()
                await next()
            }
            pending.removeAll()
        }
    }

    private func save(pinned: [BarItem], hidden: [BarItem]) {
        guard wantsPanel, tray.hasChanges, !paused, checkPermissions() else { return }
        dismiss()
        perform { [weak self] in
            guard let self else { return }
            let applied = await applyLayout(pinned: pinned, hidden: hidden)
            if !applied, !Task.isCancelled, !paused, checkPermissions() {
                alert("排列未完全应用", "部分图标已变化或无法移动，请重新打开 ABar 核对位置。")
            }
        }
    }

    /// 先收纳腾出空间，再按最终顺序插入常驻项。只操作仍与预览一致的窗口。
    private func applyLayout(pinned: [BarItem], hidden: [BarItem]) async -> Bool {
        guard var bar = await readBar() else { return false }
        let requested = pinned + hidden
        let keys = Dictionary(uniqueKeysWithValues: requested.map { ($0.id, $0.key) })
        func matches(_ item: BarItem) -> Bool { keys[item.id] == item.key }
        let desired = pinned.map(\.id)
        let toHide = bar.items.filter { $0.pinned && matches($0) && !desired.contains($0.id) }
        for item in toHide {
            guard !Task.isCancelled, !paused else { return false }
            guard let source = bar.items.first(where: { $0.id == item.id && matches($0) && $0.pinned }) else { continue }
            _ = await interaction.move(source, nextTo: bar.divider, after: false)
            guard let updated = await readBar() else { return false }
            bar = updated
        }

        // 差异中的插入项包含新常驻和重排项。其余图标保留原位，避免多余的模拟拖动。
        let current = bar.items.filter {
            $0.pinned && matches($0) && $0.window.frame.midX > bar.anchor.frame.midX
        }.map(\.id)
        for case let .insert(index, id, _) in desired.difference(from: current).insertions {
            guard !Task.isCancelled, !paused else { return false }
            guard let source = bar.items.first(where: { $0.id == id && matches($0) }) else { continue }
            let placed = bar.items.filter { $0.pinned && matches($0) && $0.window.frame.midX > bar.anchor.frame.midX }
            let previous = desired.prefix(index).reversed().compactMap { prior in
                placed.first { $0.id == prior }
            }.first
            _ = await interaction.move(source, nextTo: previous?.window ?? bar.anchor, after: true)
            guard let updated = await readBar() else { return false }
            bar = updated
        }

        guard !Task.isCancelled, !paused, checkPermissions() else { return false }
        snapshot = bar
        let live = bar.items.filter { matches($0) }
        let liveKeys = Set(live.map(\.key))
        let visible = live.filter(\.pinned)
        let concealed = Set(live.filter { !$0.pinned }.map(\.key))
        let arranged = hidden.map(\.key).filter { concealed.contains($0) }
        // 保存系统实际接受的结果，保留暂时退出的应用。移动失败的常驻项仍可从下栏找到。
        pins = visible.map(\.key) + pins.filter { !liveKeys.contains($0) }
        order = arranged + pinned.map(\.key).filter { concealed.contains($0) } + order.filter { !liveKeys.contains($0) }
        defaults.set(pins, forKey: "pins")
        defaults.set(order, forKey: "trayOrder")
        blocked.subtract(live.map(\.id))
        return live.count == requested.count && visible.map(\.id) == desired
            && visible.allSatisfy { $0.window.frame.midX > bar.anchor.frame.midX }
    }

    private func open(_ item: BarItem, right: Bool, at point: CGPoint, from view: NSView) {
        guard wantsPanel, !inMenu, !paused, checkPermissions() else { return }
        guard !tray.hasChanges else {
            tray.showName("先保存或按 Esc 取消")
            return
        }
        let usePointer = NSEvent.modifierFlags.contains(.option)
        if item.isInputSource && !right && !usePointer {
            inMenu = true
            let menu = InputSourceMenu()
            let result = withExtendedLifetime(menu) { menu.show(from: view) }
            inMenu = false
            switch result {
            case .cancelled: return
            case .selected:
                dismiss()
                return
            case .failed:
                tray.showName("切换失败，请打开原菜单")
                return
            case .original: break
            }
        }
        perform { [weak self] in
            guard let self, wantsPanel, !Task.isCancelled, let bar = await readBar(),
                  wantsPanel, !tray.tracking, !tray.hasChanges, !inMenu else { return }
            guard let source = bar.items.first(where: { $0.id == item.id && $0.key == item.key }),
                  source.window.frame.size == item.window.frame.size else {
                note = "图标已变化，请重新点击"
                display(bar)
                await refreshImages(bar)
                return
            }
            if !usePointer {
                let before = interaction.openMenus(for: source)
                let result = await interaction.activate(source, right: right, at: point)
                guard !Task.isCancelled, !paused, wantsPanel, !tray.hasChanges, !tray.tracking, checkPermissions() else { return }
                let menuOpened = !interaction.openMenus(for: source).subtracting(before).isEmpty
                switch result {
                case .performed:
                    if !menuOpened && !right && source.window.frame.width > TrayLayout.step {
                        await refreshImages(bar)
                    } else {
                        dismiss()
                    }
                    return
                case .unconfirmed:
                    if menuOpened {
                        dismiss()
                    } else {
                        tray.showName("响应未确认，可按住 ⌥ 点击")
                    }
                    return
                case .changed:
                    tray.showName("图标已变化，请重新点击")
                    return
                case .unsupported: break
                }
            }
            guard !tray.tracking, !inMenu else { return }
            dismiss()
            if !source.pinned {
                _ = await interaction.move(source, nextTo: bar.anchor, after: true)
                try? await Task.sleep(for: .milliseconds(80))
            }
            guard !Task.isCancelled, !paused, checkPermissions() else { return }
            let before = interaction.openMenus(for: source)
            var clicked = false
            if !wantsPanel {
                clicked = await interaction.click(source, right: right, at: point, divider: bar.divider.id)
            }
            if clicked && !source.pinned {
                var appeared = false
                var tick = 0
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(150))
                    if Task.isCancelled || wantsPanel || paused { break }
                    let open = interaction.openMenus(for: source).subtracting(before)
                    if open.isEmpty && (appeared || tick >= 8) { break }
                    appeared = appeared || !open.isEmpty
                    tick += 1
                }
            }
            guard !Task.isCancelled, !paused else { return }
            if !source.pinned {
                if let position = interaction.windows.frame(source.id),
                   let split = interaction.windows.frame(bar.divider.id), position.midX > split.midX {
                    _ = await interaction.move(source, nextTo: bar.divider, after: false)
                }
            }
            if !clicked && !wantsPanel {
                note = interaction.windows.frame(source.id)?.size == source.window.frame.size
                    ? "无法打开，请拖到菜单栏" : "图标已变化，请重新点击"
                wantsPanel = true
            }
            snapshot = await readBar()
            if let snapshot, wantsPanel {
                display(snapshot)
                await refreshImages(snapshot)
            }
        }
    }

    private func options(_ sender: NSButton?) {
        guard !inMenu else { return }
        inMenu = true
        defer { inMenu = false }
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            return item
        }
        if #unavailable(macOS 27) {
            _ = add(paused ? "恢复收纳" : "暂停收纳，全部显示", #selector(togglePause))
            let sizing = NSMenu()
            for value in 3...8 {
                let item = sizing.addItem(withTitle: "\(value) 个", action: #selector(resize(_:)), keyEquivalent: "")
                item.tag = value
                item.target = self
                item.state = value == columns ? .on : .off
            }
            let size = menu.addItem(withTitle: "每行图标数", action: nil, keyEquivalent: "")
            size.submenu = sizing
            menu.addItem(.separator())
            let permissions = Permissions()
            let title = permissions.granted ? "检查必需权限…" : permissions.actionTitle + "…"
            add(title, #selector(reviewPermissions(_:))).representedObject = permissions
            let login = add("登录时启动", #selector(toggleLogin))
            login.state = SMAppService.mainApp.status == .enabled ? .on : .off
            menu.addItem(.separator())
            let tip = shortcut == nil ? "快捷键不可用" : "展开或收起  ⌃⌥⌘B"
            menu.addItem(withTitle: tip, action: nil, keyEquivalent: "")
        }
        _ = add("退出 ABar", #selector(quit))
        if let sender, sender.window?.isVisible == true {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 3), in: sender)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    @objc private func resize(_ sender: NSMenuItem) {
        columns = sender.tag
        defaults.set(columns, forKey: "columns")
        if let snapshot { display(snapshot) }
    }

    private func stopCollecting() {
        pending.removeAll()
        work?.cancel()
        dismiss()
        tray.images = [:]
        snapshot = nil
        divider.length = 1
        blocked.removeAll()
        failures = 0
    }

    @objc private func togglePause() {
        paused.toggle()
        defaults.set(paused, forKey: "paused")
        if paused {
            stopCollecting()
        } else {
            guard checkPermissions(bringForward: true) else { return }
            Task { @MainActor in self.refresh() }
        }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
                if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            }
        } catch { alert("无法更改登录项", error.localizedDescription) }
    }

    @objc private func reviewPermissions(_ sender: NSMenuItem) {
        guard let displayed = sender.representedObject as? Permissions else { return }
        // 等菜单关闭后再切换到系统设置，避免菜单退出时把焦点交还给原应用。
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.dismiss()
            if self.checkPermissions() {
                self.alert("必需权限已开启", "ABar 已获得辅助功能和屏幕录制权限。")
            } else if displayed == self.lastPermissions {
                self.requestPermission(displayed)
            } else {
                self.showPermissionWindow()
            }
        }
    }

    /// 定时刷新只在授权状态改变时显示引导。用户关闭后可通过菜单栏或快捷键继续。
    private func checkPermissions(bringForward: Bool = false) -> Bool {
        let permissions = Permissions()
        let changed = permissions != lastPermissions
        if changed {
            lastPermissions = permissions
            permissionWindow?.close()
            permissionWindow = nil
        }
        guard !permissions.granted else { return true }
        if changed {
            stopCollecting()
            let view = PermissionView(permissions: permissions, request: { [weak self] in
                self?.requestPermission(permissions)
            }, later: { [weak self] in
                self?.permissionWindow?.close()
            })
            let window = NSWindow(contentViewController: NSHostingController(rootView: view))
            window.title = "ABar 权限设置"
            window.styleMask = [.titled, .closable]
            window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            window.isReleasedWhenClosed = false
            window.center()
            permissionWindow = window
        }
        if changed || bringForward { showPermissionWindow() }
        return false
    }

    private func showPermissionWindow() {
        guard let window = permissionWindow else { return }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }

    private func requestPermission(_ displayed: Permissions) {
        // 系统设置可能在点击前刚刚更新，不将对当前步骤的确认沿用到下一项。
        guard !displayed.granted, displayed == Permissions() else { refresh(); return }
        permissionWindow?.orderOut(nil)
        let pane: String
        if !displayed.accessibility {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
            _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
            pane = "Accessibility"
        } else {
            _ = CGRequestScreenCaptureAccess()
            pane = "ScreenCapture"
        }
        guard displayed == Permissions() else { refresh(); return }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane),
              NSWorkspace.shared.open(url) else {
            showPermissionWindow()
            let section = displayed.accessibility ? "屏幕与系统音频录制" : "辅助功能"
            alert("无法打开系统设置", "请在“系统设置 → 隐私与安全性 → \(section)”中开启 ABar。")
            return
        }
    }

    private func alert(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        NSApp.activate()
        alert.runModal()
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
