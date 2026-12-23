import AppKit
import CoreGraphics

private final class TopDownView: NSView {
    override var isFlipped: Bool { true }
}

/// 只有主面板接收键盘事件，透明拖动区域不参与焦点切换。
private final class TrayWindow: NSPanel {
    var acceptsKeyboard = false
    override var canBecomeKey: Bool { acceptsKeyboard }
}

/// 面板打开时给常驻图标加独立的透明拖动区域，不接管其他菜单栏区域。
private final class IconCell: NSView {
    let item: BarItem
    let overlay: Bool
    weak var tray: TrayPanel?
    private var origin: CGPoint?
    private var longPress: Task<Void, Never>?
    private var hovered = false
    private var picture: NSImage?
    private var imageRect = CGRect.zero
    private var hasOriginal = false
    private var speed: String?
    private var tracking: NSTrackingArea?

    init(_ item: BarItem, frame: CGRect, tray: TrayPanel, overlay: Bool) {
        self.item = item
        self.tray = tray
        self.overlay = overlay
        super.init(frame: frame)
        toolTip = item.name
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(item.name)
        updateImage()
    }

    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func updateImage() {
        guard let tray, !overlay else { return }
        speed = tray.speeds[item.speedTarget]
        setAccessibilityValue(speed)
        if speed != nil {
            picture = item.fallbackIcon
            needsDisplay = true
            return
        }
        let original = tray.original(for: item)
        hasOriginal = original != nil
        picture = original ?? item.fallbackIcon
        let size = hasOriginal ? item.window.frame.size : picture?.size ?? CGSize(width: 22, height: 22)
        let scale = min(1, bounds.width / size.width, bounds.height / size.height)
        let w = size.width * scale
        let h = size.height * scale
        let rect = CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
        imageRect = backingAlignedRect(rect, options: .alignAllEdgesNearest)
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { updateImage() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        needsDisplay = true
        tray?.showName(item.name)
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        needsDisplay = true
        tray?.showName(nil)
    }

    override func draw(_ dirtyRect: NSRect) {
        if overlay {
            NSColor.black.withAlphaComponent(0.01).setFill()
            bounds.fill()
        }
        if hovered {
            NSColor.controlAccentColor.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9).fill()
        }
        NSGraphicsContext.current?.imageInterpolation = .high
        if let speed {
            drawSpeed(speed)
        } else {
            picture?.draw(in: imageRect)
        }
    }

    private func drawSpeed(_ speed: String) {
        let area = bounds.insetBy(dx: 2, dy: 2)
        let style = NSMutableParagraphStyle()
        style.alignment = .right
        let text = NSAttributedString(string: speed, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor.white, .paragraphStyle: style
        ])
        let size = text.boundingRect(with: CGSize(width: 2048, height: 100),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading]).integral.size
        let iconWidth: CGFloat = picture != nil && area.width >= size.width + 22 ? 22 : 0
        let scale = min(1, (area.width - iconWidth) / max(1, size.width), area.height / max(1, size.height))
        let x = area.midX - (iconWidth + size.width * scale) / 2
        if iconWidth > 0 {
            picture?.draw(in: CGRect(x: x, y: area.midY - 9, width: 18, height: 18))
        }
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.translateBy(x: x + iconWidth, y: area.midY - size.height * scale / 2)
        context.scaleBy(x: scale, y: scale)
        text.draw(in: CGRect(origin: .zero, size: size))
        context.restoreGState()
    }

    /// 图像和命中共用同一矩形。传递左上角为原点的比例，移动真实窗口后再换算成屏幕坐标。
    private func click(_ event: NSEvent, right: Bool) {
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        if !overlay && (speed != nil || item.isWiFi) {
            tray?.onClick?(item, right, CGPoint(x: 0.5, y: 0.5), self)
            return
        }
        let rect = overlay ? bounds : imageRect
        if (!overlay && !hasOriginal) || !rect.contains(point) {
            if item.window.frame.width <= TrayLayout.step {
                tray?.onClick?(item, right, CGPoint(x: 0.5, y: 0.5), self)
            } else if !hasOriginal && !overlay {
                tray?.showName("暂时无法获取原图标")
            }
            return
        }
        let relative = CGPoint(x: (point.x - rect.minX) / rect.width,
                               y: (rect.maxY - point.y) / rect.height)
        tray?.onClick?(item, right, relative, self)
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        let start = window.convertPoint(toScreen: event.locationInWindow)
        origin = start
        tray?.tracking = true
        longPress?.cancel()
        longPress = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, origin != nil, self.window?.isVisible == true,
                  let tray, tray.tracking, !tray.dragging else { return }
            tray.drag(item, to: start)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin, let window, tray?.tracking == true else { return }
        let p = window.convertPoint(toScreen: event.locationInWindow)
        if hypot(p.x - origin.x, p.y - origin.y) >= 4 || tray?.dragging == true {
            tray?.drag(item, to: p)
        }
    }

    override func mouseUp(with event: NSEvent) {
        longPress?.cancel()
        longPress = nil
        guard let origin, let tray, tray.tracking, let window else { return }
        self.origin = nil
        tray.tracking = false
        let p = window.convertPoint(toScreen: event.locationInWindow)
        let moved = hypot(p.x - origin.x, p.y - origin.y) >= 4
        if tray.dragging || moved {
            tray.drop(item, at: moved ? p : nil)
        } else {
            click(event, right: false)
        }
    }

    override func rightMouseDown(with event: NSEvent) { tray?.tracking = true }

    override func rightMouseUp(with event: NSEvent) {
        tray?.tracking = false
        click(event, right: true)
    }

    override func accessibilityPerformPress() -> Bool {
        guard item.window.frame.width <= TrayLayout.step || speed != nil || item.isWiFi else { return false }
        tray?.onClick?(item, false, CGPoint(x: 0.5, y: 0.5), self)
        return true
    }
}

/// 下拉面板随实际行数伸缩。常驻区同时提供被刘海或应用菜单挡住的图标入口。
final class TrayPanel {
    private enum Destination {
        case bar(Int)
        case tray(Int)
    }

    var onClick: ((BarItem, Bool, CGPoint, NSView) -> Void)?
    var onSave: (([BarItem], [BarItem]) -> Void)?
    var onOptions: ((NSButton) -> Void)?
    var tracking = false
    private(set) var dragging = false
    private(set) var hasChanges = false
    var isVisible: Bool { panel.isVisible }
    var images = [CGWindowID: NSImage]() {
        didSet {
            if isVisible { cells.forEach { $0.updateImage() } }
        }
    }

    private let panel = TrayPanel.makePanel(acceptsKeyboard: true)
    private let ghost = TrayPanel.makePanel()
    private let grid = TopDownView()
    private let caption = NSTextField(labelWithString: "")
    private let save = NSButton()
    private let options = NSButton()
    private let indicator = NSView()
    private var shields = [NSPanel]()
    private var cells = [IconCell]()
    private var speedTask: Task<Void, Never>?
    fileprivate private(set) var speeds = [ItemSource.SpeedTarget: String]()
    private var pinned = [BarItem]()
    private var hidden = [BarItem]()
    private var initialPinned = [CGWindowID]()
    private var initialHidden = [CGWindowID]()
    private var bar = CGRect.zero
    private var anchor = CGRect.zero
    private var available = CGRect.zero
    private var columns = 5
    private var arrangement: TrayLayout?
    private var message: String?
    private let padding: CGFloat = 10

    private static func makePanel(acceptsKeyboard: Bool = false) -> NSPanel {
        let window = TrayWindow(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
        window.acceptsKeyboard = acceptsKeyboard
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .popUpMenu
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        return window
    }

    init() {
        let surface = NSView()
        panel.title = "ABar"
        panel.appearance = NSAppearance(named: .darkAqua)
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 19
        surface.layer?.masksToBounds = true
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .clear
            glass.tintColor = NSColor.black.withAlphaComponent(0.32)
            glass.cornerRadius = 19
            // 在浅色窗口上保持白色菜单栏图标的对比度，仅压暗玻璃内侧。
            surface.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.38).cgColor
            glass.contentView = surface
            panel.contentView = glass
        } else {
            surface.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.48).cgColor
            panel.contentView = surface
        }
        panel.hasShadow = true
        ghost.ignoresMouseEvents = true
        ghost.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
        ghost.hasShadow = true
        surface.addSubview(grid)
        caption.font = .systemFont(ofSize: 11, weight: .medium)
        caption.textColor = .white.withAlphaComponent(0.88)
        caption.lineBreakMode = .byTruncatingTail
        surface.addSubview(caption)
        save.title = "保存"
        save.target = self
        save.action = #selector(saveClicked)
        save.bezelStyle = .rounded
        save.controlSize = .small
        save.keyEquivalent = "s"
        save.keyEquivalentModifierMask = .command
        save.toolTip = "收起面板并应用排列，按 Esc 放弃更改"
        surface.addSubview(save)
        options.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "选项")
        options.target = self
        options.action = #selector(optionsClicked)
        options.isBordered = false
        options.contentTintColor = .white
        options.toolTip = "ABar 设置"
        surface.addSubview(options)
        indicator.wantsLayer = true
        indicator.layer?.cornerRadius = 1.5
        indicator.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
    }

    @objc private func optionsClicked(_ sender: NSButton) { onOptions?(sender) }

    @objc private func saveClicked() {
        guard hasChanges, !tracking else { return }
        onSave?(pinned, hidden)
    }

    func original(for item: BarItem) -> NSImage? {
        guard !item.isWiFi, let image = images[item.id], image.size == item.window.frame.size else { return nil }
        return image
    }

    func showName(_ name: String?) {
        caption.stringValue = name ?? message ?? ""
        caption.isHidden = caption.stringValue.isEmpty
        caption.toolTip = caption.isHidden ? nil : caption.stringValue
    }

    func present(anchor: CGRect, screen: NSScreen, pinned: [BarItem], hidden: [BarItem],
                 columns: Int, message: String?) {
        guard !tracking else { return }
        self.columns = columns
        if hasChanges {
            layout()
            return
        }
        self.anchor = anchor
        self.pinned = pinned
        self.hidden = hidden
        initialPinned = pinned.map(\.id)
        initialHidden = hidden.map(\.id)
        self.message = message
        available = screen.visibleFrame
        let h = max(NSStatusBar.system.thickness, screen.frame.maxY - anchor.minY)
        bar = CGRect(x: screen.frame.minX, y: screen.frame.maxY - h, width: screen.frame.width, height: h)
        layout()
        removeShields()
        for item in pinned where item.window.onScreen {
            let rect = item.window.frame.flippedBetweenScreens
            guard bar.contains(CGPoint(x: rect.midX, y: rect.midY)), !rect.intersects(anchor),
                  rect.minX >= (screen.auxiliaryTopRightArea?.minX ?? screen.frame.minX) else { continue }
            let shield = Self.makePanel()
            shield.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            shield.setAccessibilityElement(false)
            shield.hasShadow = false
            shield.setFrame(rect, display: false)
            shield.contentView = IconCell(item, frame: CGRect(origin: .zero, size: rect.size), tray: self, overlay: true)
            shield.orderFrontRegardless()
            shields.append(shield)
        }
        panel.makeKeyAndOrderFront(nil)
        if speedTask == nil {
            speedTask = Task { [weak self] in
                while let self, !Task.isCancelled, isVisible {
                    let next = ContinuousClock.now.advanced(by: .seconds(1))
                    await refreshSpeeds()
                    try? await Task.sleep(until: next, clock: .continuous)
                }
            }
        }
    }

    private func refreshSpeeds() async {
        let targets = cells.compactMap { $0.item.isWiFi ? nil : $0.item.speedTarget }
        guard !targets.isEmpty else { speeds.removeAll(); return }
        let worker = Task.detached(priority: .utility) { ItemSource.readSpeeds(targets) }
        let values = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, isVisible else { return }
        let previous = speeds
        speeds = values
        for cell in cells where previous[cell.item.speedTarget] != values[cell.item.speedTarget] {
            cell.updateImage()
        }
    }

    private func layout() {
        let top = bar.minY - 5
        let footer: CGFloat = 29
        let maxHeight = max(1, top - available.minY - 10 - padding - footer)
        let maxWidth = max(TrayLayout.step, available.width - 2 * padding - 10)
        var count = columns
        var layout: TrayLayout
        // 只在行高总和超出屏幕时临时增加列数，不改变用户设置。
        repeat {
            layout = TrayLayout(pinned: pinned, hidden: hidden, columns: count, maximumWidth: maxWidth)
            if layout.hidden.bottom <= maxHeight || CGFloat(count) * TrayLayout.step >= maxWidth { break }
            count += 1
        } while true
        arrangement = layout
        let contentHeight = layout.hidden.bottom
        // 用尽可用宽度仍放不下时，等比缩放整个网格，拖放与点击仍使用原始布局坐标。
        let scale = min(1, maxHeight / contentHeight)
        let gridWidth = layout.width * scale
        let gridHeight = contentHeight * scale
        let width = max(3 * TrayLayout.step, ceil(gridWidth)) + padding * 2
        let height = ceil(gridHeight) + padding + footer
        // 常驻项会挤动入口，整理期间保持面板左上角不动。重新打开时再对齐入口。
        let proposedX = panel.isVisible && available.intersects(panel.frame) ? panel.frame.minX : anchor.midX - width / 2
        let x = max(available.minX + 5, min(proposedX, available.maxX - width - 5))
        let frame = CGRect(x: x, y: top - height, width: width, height: height)
        if panel.frame != frame { panel.setFrame(frame, display: true) }
        options.frame = CGRect(x: width - 35, y: 3, width: 28, height: 26)
        save.isHidden = !hasChanges
        save.frame = CGRect(x: width - 92, y: 4, width: 56, height: 24)
        caption.frame = CGRect(x: 14, y: 8, width: width - (hasChanges ? 110 : 50), height: 16)
        caption.alignment = .left
        showName(nil)
        grid.subviews.forEach { $0.removeFromSuperview() }
        cells.removeAll()
        grid.frame = CGRect(x: (width - gridWidth) / 2, y: footer, width: gridWidth, height: gridHeight)
        grid.bounds = CGRect(x: 0, y: 0, width: layout.width, height: contentHeight)
        label("菜单栏常驻", y: 0)
        addCells(pinned, section: layout.pinned, empty: "拖到这里常驻")
        label("下拉收纳", y: layout.pinned.bottom)
        addCells(hidden, section: layout.hidden, empty: "拖到这里收纳")
    }

    private func label(_ text: String, y: CGFloat) {
        let field = NSTextField(labelWithString: text)
        field.textColor = .white.withAlphaComponent(0.82)
        field.font = .systemFont(ofSize: 11, weight: .medium)
        field.frame = CGRect(x: 4, y: y + 3, width: grid.bounds.width - 8, height: 17)
        grid.addSubview(field)
    }

    private func addCells(_ items: [BarItem], section: TrayLayout.Section, empty: String) {
        if items.isEmpty { label(empty, y: section.top + 8) }
        for (item, rect) in zip(items, section.frames) {
            let cell = IconCell(item, frame: rect, tray: self, overlay: false)
            grid.addSubview(cell)
            cells.append(cell)
        }
    }

    private func destination(at point: CGPoint, preview: Bool = false) -> Destination? {
        if bar.contains(point) {
            if let index = pinned.firstIndex(where: { $0.pinned && $0.window.frame.flippedBetweenScreens.contains(point) }) {
                return .bar(index + (point.x >= pinned[index].window.frame.midX ? 1 : 0))
            }
            return .bar(0)
        }
        guard panel.frame.contains(point), let arrangement else { return nil }
        let p = grid.convert(panel.convertPoint(fromScreen: point), from: nil)
        let inPinned = p.y < arrangement.pinned.bottom
        let section = inPinned ? arrangement.pinned : arrangement.hidden
        let (index, marker) = section.insertion(at: p)
        if preview {
            indicator.frame = CGRect(x: min(grid.bounds.width - 3, max(0, marker.x - 1.5)),
                                     y: marker.y + 6, width: 3, height: TrayLayout.step - 12)
            grid.addSubview(indicator)
        }
        return inPinned ? .bar(index) : .tray(index)
    }

    func drag(_ item: BarItem, to point: CGPoint) {
        if !dragging {
            dragging = true
            let view = NSImageView()
            view.image = original(for: item) ?? item.fallbackIcon
            view.imageScaling = .scaleProportionallyUpOrDown
            ghost.contentView = view
        }
        let width = min(grid.frame.width, max(30, item.window.frame.width))
        ghost.setFrame(CGRect(x: point.x - width / 2, y: point.y - 15, width: width, height: 30), display: true)
        if !ghost.isVisible { ghost.orderFrontRegardless() }
        indicator.removeFromSuperview()
        let inPinned = pinned.contains { $0.id == item.id }
        switch destination(at: point, preview: true) {
        case .bar:
            showName(inPinned ? "放开以排序" : "放开以常驻")
        case .tray:
            showName(inPinned ? "放开以收纳" : "放开以排序")
        case nil:
            showName("放开以取消")
        }
    }

    func drop(_ item: BarItem, at point: CGPoint?) {
        dragging = false
        ghost.orderOut(nil)
        ghost.contentView = nil
        indicator.removeFromSuperview()
        showName(nil)
        guard let point, let dest = destination(at: point) else { return }
        // 插入位置按移除前的网格计算。同一栏内向后移时，要扣除原来的位置。
        let upper = pinned.firstIndex { $0.id == item.id }
        let lower = hidden.firstIndex { $0.id == item.id }
        if let upper { pinned.remove(at: upper) }
        else if let lower { hidden.remove(at: lower) }
        else { return }
        switch dest {
        case .bar(let index):
            pinned.insert(item, at: index - ((upper ?? Int.max) < index ? 1 : 0))
        case .tray(let index):
            hidden.insert(item, at: index - ((lower ?? Int.max) < index ? 1 : 0))
        }
        hasChanges = pinned.map(\.id) != initialPinned || hidden.map(\.id) != initialHidden
        message = nil
        layout()
    }

    func removeShields() {
        shields.forEach { $0.orderOut(nil) }
        shields.removeAll()
    }

    func close() {
        speedTask?.cancel()
        speedTask = nil
        speeds.removeAll()
        guard isVisible || dragging || !shields.isEmpty else { return }
        tracking = false
        dragging = false
        hasChanges = false
        ghost.orderOut(nil)
        ghost.contentView = nil
        removeShields()
        panel.orderOut(nil)
        grid.subviews.forEach { $0.removeFromSuperview() }
        cells.removeAll()
        // 下次展开时重新获取控制条，避免操作上次收起前的播放状态。
        images = images.filter { $0.value.size.width <= TrayLayout.step }
    }
}
