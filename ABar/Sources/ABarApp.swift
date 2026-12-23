import SwiftUI
import OSLog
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
    private let menuLog = Logger(subsystem: "top.yayalu.ABar", category: "menu")
    private let tray = TrayPanel()
    private var anchor: NSStatusItem!
    private var divider: NSStatusItem!
    private var presented: BarSnapshot?
    private var permissionWindow: NSWindow?
    private var lastPermissions: Permissions?
    private var work: Task<Void, Never>?
    private var pending: [() async -> Void] = []
    private var panelRefresh: Task<Void, Never>?
    private var globalMonitor: Any?
    private var keyMonitor: Any?
    private var wantsPanel = false
    private var inMenu = false
    private struct OriginalMenu {
        let item: BarItem
        let processes: Set<pid_t>
        let existing: Set<CGWindowID>
        var returnTo: StatusWindow?
    }
    private var originalMenu: OriginalMenu? {
        didSet {
            if (oldValue == nil) != (originalMenu == nil) {
                tray.setOriginalMenuActive(originalMenu != nil)
            }
        }
    }
    private var failures = 0
    private var blocked = Set<CGWindowID>()
    private var paused = false
    private var order = [String]()
    private var pins = [String]()
    private var note: String?
    private let expandedLength: CGFloat = 10_000

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        order = defaults.stringArray(forKey: "trayOrder") ?? []
        pins = defaults.stringArray(forKey: "pins") ?? []
        paused = defaults.bool(forKey: "paused")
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
        tray.onClick = { [weak self] item, right, view in
            self?.open(item, right: right, from: view)
        }
        tray.onOptions = { [weak self] sender in self?.options(sender) }
        if #available(macOS 27, *) {
            alert("当前系统暂不支持图标移动", "ABar 的菜单栏布局适用于 macOS 15 和 26，已保持所有图标原样显示。")
        } else {
            restoreLayout()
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
        work?.cancel()
        dismiss()
        divider.length = 1
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !wantsPanel { togglePanel() }
        return true
    }

    @objc private func toggle(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent, interaction.isSyntheticEvent(event) { return }
        if NSApp.currentEvent?.type == .rightMouseUp { options(sender) } else { togglePanel() }
    }

    private func togglePanel() {
        if wantsPanel { dismiss(); return }
        if #available(macOS 27, *) { options(anchor.button); return }
        guard checkPermissions(bringForward: true) else { return }
        if paused { options(anchor.button); return }
        wantsPanel = true
        note = nil
        perform { [weak self] in
            guard let self, wantsPanel else { return }
            await update()
        }
    }

    private func dismiss() {
        panelRefresh?.cancel()
        panelRefresh = nil
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let globalMonitor {
            NSEvent.removeMonitor(globalMonitor)
            self.globalMonitor = nil
        }
        wantsPanel = false
        originalMenu = nil
        presented = nil
        tray.close()
    }

    /// 仅启动或恢复收纳时执行一次。其余时间由打开面板触发布局校验。
    private func restoreLayout() {
        guard !paused, checkPermissions() else { return }
        perform { [weak self] in await self?.update() }
    }

    /// 展开时共用一个刷新任务。初次排列已经由打开操作读取，只需补充动态文字。
    private func startPanelRefresh() {
        guard panelRefresh == nil, wantsPanel, tray.isVisible else { return }
        panelRefresh = Task { [weak self] in
            var first = true
            while let self, !Task.isCancelled, wantsPanel, tray.isVisible {
                let next = ContinuousClock.now.advanced(by: .seconds(1))
                if !inMenu, !tray.tracking, checkPermissions() {
                    if !first, let menu = originalMenu, !menuIsOpen(menu) {
                        originalMenu = nil
                        if menu.returnTo != nil {
                            perform { [weak self] in await self?.returnItem(menu) }
                            return
                        }
                    }
                    if !first, originalMenu == nil, !tray.hasChanges { await update() }
                    guard !Task.isCancelled, wantsPanel, tray.isVisible else { return }
                    if !tray.tracking && !inMenu { await tray.refreshSpeeds() }
                }
                first = false
                do { try await Task.sleep(until: next, clock: .continuous) }
                catch { return }
            }
        }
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
        guard var bar = await readBar(), !Task.isCancelled else {
            if !Task.isCancelled, !tray.tracking, !tray.hasChanges { layoutUnavailable() }
            return
        }
        guard !paused, !tray.tracking, !tray.hasChanges, !inMenu else { return }
        if divider.length != expandedLength {
            divider.length = expandedLength
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled, let collapsed = await readBar(),
                  collapsed.divider.frame.width > 2000,
                  bar.items.allSatisfy({ old in collapsed.items.contains { $0.id == old.id } }) else {
                if !Task.isCancelled { layoutUnavailable() }
                return
            }
            bar = collapsed
        }
        guard bar.hasVisibleAnchor else {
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
            presented = nil
            for item in misplaced {
                guard !Task.isCancelled, !paused, !tray.tracking else { return }
                if inMenu || NSEvent.pressedMouseButtons != 0 { break }
                let success: Bool
                if let index = pins.firstIndex(of: item.key) {
                    let placed = bar.items.filter { $0.pinned && $0.window.frame.midX > bar.anchor.frame.midX }
                    let next = pins.dropFirst(index + 1).compactMap { key in placed.first { $0.key == key } }.first
                    let neighbor = next?.window ?? placed.last?.window ?? bar.anchor
                    success = await interaction.move(item, nextTo: neighbor, after: next == nil)
                } else {
                    success = await hide(item, behind: bar.divider)
                }
                if !success { blocked.insert(item.id) }
                guard let updated = await readBar() else {
                    if !Task.isCancelled, !paused, wantsPanel { dismiss() }
                    return
                }
                bar = updated
            }
        }
        guard !Task.isCancelled, !tray.tracking, !tray.hasChanges else { return }
        guard bar.hasVisibleAnchor else {
            layoutUnavailable()
            return
        }
        // 打开菜单会临时移动实际窗口，面板顺序只跟随用户拖放和新图标加入。
        let additions = bar.items.filter { !$0.pinned && !order.contains($0.key) }.map(\.key)
        if !additions.isEmpty {
            order += additions
            defaults.set(order, forKey: "trayOrder")
        }
        if wantsPanel, presented != bar { display(bar) }
    }

    private func layoutUnavailable() {
        divider.length = 1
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
                     hidden: orderedHidden(bar), message: note)
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, !self.inMenu, self.tray.isVisible, event.keyCode == kVK_Escape else { return event }
                self.dismiss()
                return nil
            }
        }
        if globalMonitor == nil {
            globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
                [weak self] event in
                guard let self, !self.inMenu, !self.tray.tracking, !self.interaction.isSyntheticEvent(event) else { return }
                if let menu = self.originalMenu, let point = event.cgEvent?.location {
                    if self.interaction.windows.frame(menu.item.id)?.contains(point) == true ||
                        self.menuIsOpen(menu, at: point) { return }
                }
                self.dismiss()
            }
        }
    }

    private func perform(_ operation: @escaping () async -> Void) {
        pending.append(operation)
        guard work == nil else { return }
        // 取消只读刷新，防止它在点击、保存期间回写已过期的面板。
        panelRefresh?.cancel()
        panelRefresh = nil
        work = Task { [weak self] in
            guard let self else { return }
            defer {
                work = nil
                if !Task.isCancelled { startPanelRefresh() }
            }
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

    /// 系统托管项可能拒绝定向移动。收纳时短暂缩窄分隔项，在屏幕内重试。
    private func hide(_ item: BarItem, behind split: StatusWindow) async -> Bool {
        if await interaction.move(item, nextTo: split, after: false) { return true }
        guard !Task.isCancelled, !paused, !tray.tracking, !inMenu, checkPermissions(),
              NSEvent.pressedMouseButtons == 0, divider.length == expandedLength,
              let source = interaction.windows.frame(item.id),
              let boundary = interaction.windows.frame(split.id) else { return false }
        if source.midX < boundary.midX { return true }

        divider.length = NSStatusBar.system.thickness
        if await waitForDivider(split.id, expanded: false), !inMenu, !tray.tracking,
           let current = interaction.windows.frame(item.id),
           let edge = interaction.windows.frame(split.id), current.midX > edge.midX {
            _ = await interaction.move(item, nextTo: split, after: false, mode: .visibleRetry)
        }
        // 暂停和退出会自行恢复菜单栏，不能在取消后重新收纳。
        guard !Task.isCancelled, !paused, checkPermissions() else { return false }
        divider.length = expandedLength
        guard await waitForDivider(split.id, expanded: true),
              let current = interaction.windows.frame(item.id),
              let edge = interaction.windows.frame(split.id) else { return false }
        return current.midX < edge.midX
    }

    private func waitForDivider(_ id: CGWindowID, expanded: Bool) async -> Bool {
        for _ in 0..<20 {
            do { try await Task.sleep(for: .milliseconds(20)) }
            catch { return false }
            guard !paused, !Task.isCancelled else { return false }
            if let rect = interaction.windows.frame(id),
               expanded ? rect.width > 2000 : rect.width < 100 { return true }
        }
        return false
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
            _ = await hide(source, behind: bar.divider)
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

    private func open(_ item: BarItem, right: Bool, from view: NSView) {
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
            case .cancelled, .selected: return
            case .failed:
                tray.showName("切换失败，请打开原菜单")
                return
            case .original: break
            }
        }
        perform { [weak self] in
            guard let self, wantsPanel, !Task.isCancelled else { return }
            if let previous = originalMenu {
                guard !menuIsOpen(previous) else {
                    tray.showName("请先关闭已打开的菜单")
                    return
                }
                originalMenu = nil
                await returnItem(previous)
            }
            guard wantsPanel, !Task.isCancelled, let bar = await readBar(),
                  wantsPanel, !tray.tracking, !tray.hasChanges, !inMenu else { return }
            guard let source = bar.items.first(where: { $0.id == item.id && $0.key == item.key }),
                  source.window.frame.size == item.window.frame.size else {
                note = "图标已变化，请重新点击"
                display(bar)
                return
            }
            let processes = source.menuProcesses
            let existing = Set(interaction.visibleWindows(for: source, processes: processes, includeNormal: true).keys)
            let direct = OriginalMenu(item: source, processes: processes, existing: existing)
            originalMenu = direct
            tray.showName(source.name)
            let route = usePointer ? MenuRoute.click : await accessibleMenu(direct, right: right, from: view)
            guard canContinueClick, view.window != nil else {
                if !menuIsOpen(direct) { originalMenu = nil }
                return
            }
            switch route {
            case .opened: return
            case .done:
                originalMenu = nil
                return
            case .click, .press, .reveal:
                await showOriginal(direct, bar: bar, right: right, route: route)
            }
        }
    }

    private enum MenuRoute {
        case opened, done, click, press, reveal
    }

    private var canContinueClick: Bool {
        !Task.isCancelled && !paused && wantsPanel && tray.isVisible && !tray.hasChanges &&
            !tray.tracking && !inMenu && pending.isEmpty && checkPermissions()
    }

    /// 发送动作后只核对目标的新增弹窗。超时可能表示应用已进入菜单跟踪，不能盲目再按一次。
    private func confirmOpen(_ menu: OriginalMenu) async -> Bool {
        for delay in [0, 60, 120, 180] {
            if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
            guard canContinueClick else { return false }
            if menuIsOpen(menu) { return true }
        }
        return false
    }

    private func accessibleMenu(_ menu: OriginalMenu, right: Bool, from view: NSView) async -> MenuRoute {
        let item = menu.item
        let result = await interaction.access(item) { $0.perform(kAXShowMenuAction) } ?? .changed
        guard canContinueClick else { return .done }
        if result == .changed {
            tray.showName("图标已变化，请重新点击")
            return .done
        }
        if result != .unsupported, await confirmOpen(menu) {
            menuLog.notice("Window opened by AXShowMenu for item \(item.id)")
            return .opened
        }
        guard canContinueClick, let choices = await interaction.access(item, { $0.choices() }),
              canContinueClick, view.window != nil else { return .done }
        if menuIsOpen(menu) { return .opened }
        menuLog.notice("Inspected item \(item.id), menu entries \(choices.menu.count), buttons \(choices.buttons.count), root press \(choices.pressRoot)")
        let entries = choices.menu + choices.buttons
        if !entries.isEmpty {
            originalMenu = nil
            inMenu = true
            let presenter = StatusActionMenu()
            let selection = withExtendedLifetime(presenter) { presenter.show(entries, from: view) }
            inMenu = false
            guard canContinueClick else { return .done }
            switch selection {
            case .cancelled: return .done
            case .original:
                originalMenu = menu
                return .click
            case .entry(let entry):
                let action = await interaction.access(item) { $0.perform(kAXPressAction, entry: entry) }
                guard wantsPanel else { return .done }
                switch action {
                case .sent: break
                case .unconfirmed: tray.showName("操作未确认，请检查原应用")
                default: tray.showName("菜单已变化，请重新打开")
                }
                return .done
            }
        }
        // 离屏根元素的默认动作可能在屏幕外打开弹窗。无可选子项时，先让真实图标可见。
        if result == .unsupported, !right, choices.pressRoot, item.window.frame.width <= TrayLayout.step {
            if !item.pinned { return item.hostBundlePath == nil ? .click : .press }
            let pressed = await interaction.access(item) { $0.perform(kAXPressAction) } ?? .changed
            guard canContinueClick else { return .done }
            if pressed == .changed { tray.showName("图标已变化，请重新点击"); return .done }
            if pressed == .unsupported { return .click }
            if await confirmOpen(menu) {
                menuLog.notice("Window opened by AXPress for item \(item.id)")
                return .opened
            }
            return .reveal
        }
        return result == .unsupported ? .click : .reveal
    }

    private func showOriginal(_ direct: OriginalMenu, bar: BarSnapshot, right: Bool, route: MenuRoute) async {
        let source = direct.item
        var menu = direct
        if !source.pinned { menu.returnTo = bar.divider }
        originalMenu = menu
        if !source.pinned {
            _ = await interaction.move(source, nextTo: bar.anchor, after: true)
            try? await Task.sleep(for: .milliseconds(80))
        }
        guard canContinueClick, let current = await readBar(), canContinueClick,
              let live = current.items.first(where: { $0.id == source.id && $0.key == source.key }),
              live.pid == source.pid, live.pinned, live.window.frame.size == source.window.frame.size,
              interaction.isVisible(live, divider: current.divider.id) else {
            originalMenu = nil
            await returnItem(menu)
            if wantsPanel { tray.showName("暂时无法显示，请移到常驻栏并保存") }
            menuLog.notice("No visible target for item \(source.id)")
            return
        }
        let manual = route == .reveal || live.window.frame.width > TrayLayout.step
        if menuIsOpen(menu) {
            menuLog.notice("Window appeared before click for item \(source.id)")
        } else if manual {
            tray.showName("请在菜单栏中操作")
            menuLog.notice("Revealed controls for item \(source.id)")
        } else {
            // 由辅助进程托管的图标优先对可见元素执行默认动作，超时后不再模拟点击。
            let press = route == .press
                ? await interaction.access(live) { $0.perform(kAXPressAction) } ?? .changed
                : StatusActions.Result.unsupported
            if !canContinueClick || press == .changed ||
                (press == .unsupported && !interaction.click(live, right: right, divider: current.divider.id)) {
                originalMenu = nil
                await returnItem(menu)
                if wantsPanel { tray.showName("位置已变化，请重新点击") }
                return
            }
        }
        if source.pinned {
            if !manual, await confirmOpen(menu) {
                menuLog.notice("Window opened after visible click for item \(source.id)")
            } else if !manual, wantsPanel {
                tray.showName("未检测到菜单，请在菜单栏中操作")
            }
        } else {
            await waitForMenu(menu, showBar: manual)
        }
    }

    private func menuIsOpen(_ menu: OriginalMenu, at point: CGPoint? = nil) -> Bool {
        interaction.visibleWindows(for: menu.item, processes: menu.processes).contains { id, rect in
            !menu.existing.contains(id) && (point.map { rect.contains($0) } ?? true)
        }
    }

    /// 临时展示后短暂确认弹窗是否关闭。仍在使用时交给已展开面板的每秒刷新。
    private func waitForMenu(_ menu: OriginalMenu, showBar: Bool) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        var appeared = false
        for tick in 1...20 {
            let next = min(deadline, ContinuousClock.now.advanced(by: .milliseconds(150)))
            do { try await Task.sleep(until: next, clock: .continuous) }
            catch { return }
            guard !paused, !Task.isCancelled else { return }
            let open = menuIsOpen(menu)
            if open && !appeared { menuLog.notice("Window opened after reveal for item \(menu.item.id)") }
            if !open && (appeared || (!showBar && tick >= 8) || !pending.isEmpty) { break }
            if open && !pending.isEmpty { return }
            appeared = appeared || open
            if tick == 20 || ContinuousClock.now >= deadline {
                if open { return }
                break
            }
        }
        if !appeared && !showBar && wantsPanel {
            // 普通窗口可以确认响应，但不应像弹出菜单一样一直阻止图标收回。
            let windows = interaction.visibleWindows(for: menu.item, processes: menu.processes, includeNormal: true)
            if windows.keys.contains(where: { !menu.existing.contains($0) }) {
                menuLog.notice("Application window appeared for item \(menu.item.id)")
            } else {
                tray.showName("未检测到菜单，可按住 ⌥ 再试")
                menuLog.notice("No window after click for item \(menu.item.id)")
            }
        }
        originalMenu = nil
        await returnItem(menu)
    }

    private func returnItem(_ menu: OriginalMenu) async {
        guard let divider = menu.returnTo, !Task.isCancelled, !paused,
              let position = interaction.windows.frame(menu.item.id),
              let split = interaction.windows.frame(divider.id), position.midX > split.midX else { return }
        let returned = await hide(menu.item, behind: divider)
        menuLog.notice("Returned item \(menu.item.id), success \(returned)")
        if !returned, wantsPanel, !Task.isCancelled {
            tray.showName("未能收回图标，下次展开时重试")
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
            menu.addItem(.separator())
            let permissions = Permissions()
            let title = permissions.granted ? "检查辅助功能权限…" : "授权辅助功能…"
            add(title, #selector(reviewPermissions(_:))).representedObject = permissions
            let login = add("登录时启动", #selector(toggleLogin))
            login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
        _ = add("退出 ABar", #selector(quit))
        if let sender, sender.window?.isVisible == true {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 3), in: sender)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    private func stopCollecting() {
        pending.removeAll()
        work?.cancel()
        dismiss()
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
            restoreLayout()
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
                self.alert("辅助功能已开启", "ABar 已获得辅助功能权限。")
            } else if displayed == self.lastPermissions {
                self.requestPermission(displayed)
            } else {
                self.showPermissionWindow()
            }
        }
    }

    /// 窗口关闭后不轮询权限，下一次点击入口时重新确认。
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
            let view = PermissionView(request: { [weak self] in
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
        guard !displayed.granted, displayed == Permissions() else { restoreLayout(); return }
        permissionWindow?.orderOut(nil)
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        if AXIsProcessTrustedWithOptions(options as CFDictionary) {
            restoreLayout()
            return
        }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"),
              NSWorkspace.shared.open(url) else {
            showPermissionWindow()
            alert("无法打开系统设置", "请在“系统设置 → 隐私与安全性 → 辅助功能”中开启 ABar。")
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
