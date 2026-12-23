import AppKit
import ApplicationServices
import Darwin

/// WindowServer 坐标原点在主屏左上角，AppKit 坐标原点在主屏左下角。
extension CGRect {
    var flippedBetweenScreens: CGRect {
        CGRect(x: minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - maxY, width: width, height: height)
    }
}

struct StatusWindow: Equatable {
    let id: CGWindowID
    let frame: CGRect
    let owner: pid_t
    let title: String
    let onScreen: Bool
}

struct BarItem: Identifiable, Equatable {
    let window: StatusWindow
    let pid: pid_t
    let groupPID: pid_t?
    let key: String
    let name: String
    let systemSymbol: String?
    let isInputSource: Bool
    let pinned: Bool
    var id: CGWindowID { window.id }
    var isWiFi: Bool { systemSymbol == "wifi" }
    var speedTarget: ItemSource.SpeedTarget {
        ItemSource.SpeedTarget(id: id, pid: pid, frame: window.frame)
    }

    var fallbackIcon: NSImage? {
        if systemSymbol == nil, let icon = NSRunningApplication(processIdentifier: pid)?.icon?.copy() as? NSImage {
            icon.size = NSSize(width: 24, height: 24)
            return icon
        }
        return NSImage(systemSymbolName: systemSymbol ?? "menubar.rectangle", accessibilityDescription: name)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))?
            .withSymbolConfiguration(.init(paletteColors: [.white]))
    }
}

struct BarSnapshot: Equatable {
    let anchor: StatusWindow
    let divider: StatusWindow
    let items: [BarItem]

    var hasVisibleAnchor: Bool {
        let rect = anchor.frame.flippedBetweenScreens
        return anchor.onScreen && NSScreen.screens.contains { screen in
            screen.frame.contains(rect) && rect.minX >= (screen.auxiliaryTopRightArea?.minX ?? screen.frame.minX)
        }
    }
}

/// macOS 26 的图标窗口可能统一由系统托管。按辅助功能元素的实际位置找回源应用。
nonisolated struct ItemSource: Sendable {
    let pid: pid_t
    let frame: CGRect
    let identifier: String
    let label: String

    static func read(_ processes: [pid_t]) -> [ItemSource] {
        var result = [ItemSource]()
        for pid in processes {
            if Task.isCancelled { break }
            for child in extras(pid) {
                guard let frame = bounds(of: child) else { continue }
                result.append(ItemSource(
                    pid: pid, frame: frame,
                    identifier: attribute(child, "AXIdentifier") as? String ?? "",
                    label: attribute(child, "AXDescription") as? String ?? ""
                ))
            }
        }
        return result
    }

    private static func extras(_ pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.06)
        guard let value = attribute(app, "AXExtrasMenuBar"),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return [] }
        let bar = unsafeBitCast(value, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(bar, 0.06)
        return attribute(bar, "AXChildren") as? [AXUIElement] ?? []
    }

    private static func bounds(of element: AXUIElement) -> CGRect? {
        AXUIElementSetMessagingTimeout(element, 0.06)
        var position = CGPoint.zero
        var size = CGSize.zero
        guard readValue(element, "AXPosition", .cgPoint, &position),
              readValue(element, "AXSize", .cgSize, &size), size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: position, size: size)
    }

    struct SpeedTarget: Hashable, Sendable {
        let id: CGWindowID
        let pid: pid_t
        let frame: CGRect
    }

    /// 同一进程可以有多个状态项，只读取与面板窗口位置匹配的元素。
    static func readSpeeds(_ targets: [SpeedTarget]) -> [SpeedTarget: String] {
        var result = [SpeedTarget: String]()
        for (pid, items) in Dictionary(grouping: targets, by: \.pid) {
            guard !Task.isCancelled else { break }
            for root in extras(pid) {
                guard !Task.isCancelled else { return [:] }
                guard let rect = bounds(of: root),
                      let target = items.first(where: { matches(rect, $0.frame) }) else { continue }
                let lines = speedLines(in: root)
                if !lines.isEmpty { result[target] = lines.joined(separator: "\n") }
            }
        }
        return result
    }

    private static func matches(_ rect: CGRect, _ frame: CGRect) -> Bool {
        abs(rect.midX - frame.midX) < 2 && abs(rect.midY - frame.midY) < 3 && abs(rect.width - frame.width) < 4
    }

    // 只提取速率，不把同一辅助功能描述中的其他内容带到面板。
    private static let rate = try? NSRegularExpression(
        pattern: #"(?i)[↑↓⇧⇩⬆⬇]?\h*\d+(?:[.,]\d+)*\h*(?:[kmgt]i?(?:b|bit|byte)?|b|bit|byte)s?\h*(?:/\h*s(?:ec)?|ps)\b"#
    )

    private static func speedLines(in root: AXUIElement) -> [String] {
        guard let rate else { return [] }
        let keys = ["AXRole", "AXValue", "AXTitle", "AXDescription", "AXChildren"]
        var queue = [root]
        var lines = [String]()
        // 每个元素只跨进程查询一次。限制遍历总量，不进入应用的弹出菜单。
        var index = 0
        while index < queue.count && lines.count < 2 && !Task.isCancelled {
            let element = queue[index]
            index += 1
            AXUIElementSetMessagingTimeout(element, 0.06)
            var attributes: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, keys as CFArray, [], &attributes) == .success,
                  let values = attributes as? [Any], values.count == keys.count,
                  values[0] as? String != "AXMenu" else { continue }
            let previousCount = lines.count
            for case let text as String in values[1...3] where text.utf16.count <= 256 {
                let value = text as NSString
                let matches = rate.matches(in: text, range: NSRange(location: 0, length: value.length))
                if matches.isEmpty { continue }
                for match in matches.prefix(2 - lines.count) {
                    lines.append(value.substring(with: match.range).trimmingCharacters(in: .whitespaces))
                }
                break
            }
            if lines.count == previousCount, let children = values[4] as? [AXUIElement] {
                queue.append(contentsOf: children.prefix(24 - queue.count))
            }
        }
        return lines
    }

    enum ActionResult: Sendable {
        case performed, unsupported, changed, unconfirmed
    }

    /// 只在没有发送动作或应用明确拒绝动作时回退。超时可能是原应用正在跟踪菜单。
    static func activate(pid: pid_t, frame: CGRect, point: CGPoint, wide: Bool, right: Bool) -> ActionResult {
        for root in extras(pid) {
            guard !Task.isCancelled else { return .changed }
            guard let rect = bounds(of: root), matches(rect, frame) else { continue }
            let target: AXUIElement
            let targetRect: CGRect
            if wide {
                guard let button = button(in: root, at: point, width: rect.width) else { return .unsupported }
                (target, targetRect) = button
            } else {
                target = root
                targetRect = rect
            }
            var names: CFArray?
            guard AXUIElementCopyActionNames(target, &names) == .success,
                  let actions = names as? [String] else { return .unsupported }
            let preferred = right ? [kAXShowMenuAction] : [kAXPressAction, kAXShowMenuAction]
            guard let action = preferred.first(where: actions.contains) else { return .unsupported }
            guard bounds(of: root) == rect, bounds(of: target) == targetRect,
                  !Task.isCancelled, Permissions().granted else { return .changed }
            AXUIElementSetMessagingTimeout(target, 0.5)
            switch AXUIElementPerformAction(target, action as CFString) {
            case .success: return .performed
            case .actionUnsupported, .notImplemented: return .unsupported
            case .invalidUIElement: return .changed
            default: return .unconfirmed
            }
        }
        return .unsupported
    }

    /// 对宽控制条只操作落点对应的独立按钮，不能用整条的默认动作代替。
    private static func button(in root: AXUIElement, at point: CGPoint, width: CGFloat) -> (AXUIElement, CGRect)? {
        var parents = [root]
        for _ in 0..<5 {
            var next = [AXUIElement]()
            for parent in parents {
                guard let children = attribute(parent, "AXChildren") as? [AXUIElement] else { continue }
                for child in children.prefix(48) {
                    guard !Task.isCancelled else { return nil }
                    guard let rect = bounds(of: child), rect.contains(point) else { continue }
                    let role = attribute(child, "AXRole") as? String ?? ""
                    if rect.width < width && ["AXButton", "AXCheckBox", "AXRadioButton"].contains(role) {
                        return (child, rect)
                    }
                    next.append(child)
                }
            }
            if next.isEmpty { break }
            parents = next
        }
        return nil
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func readValue(_ element: AXUIElement, _ name: String, _ type: AXValueType,
                                  _ out: UnsafeMutableRawPointer) -> Bool {
        guard let value = attribute(element, name), CFGetTypeID(value) == AXValueGetTypeID() else { return false }
        return AXValueGetValue(unsafeBitCast(value, to: AXValue.self), type, out)
    }
}

/// 只有能定位两个本应用的状态项时才允许收纳，系统接口缺失时保持菜单栏展开。
final class StatusWindows {
    private typealias Connection = @convention(c) () -> Int32
    private typealias MenuList = @convention(c) (Int32, Int32, Int32, UnsafeMutablePointer<UInt32>, UnsafeMutablePointer<Int32>) -> Int32
    private typealias GetRect = @convention(c) (Int32, UInt32, UnsafeMutablePointer<CGRect>) -> Int32

    private static func symbol<T>(_ name: String, _ type: T.Type) -> T? {
        guard let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(address, to: type)
    }

    private let connection = StatusWindows.symbol("CGSMainConnectionID", Connection.self)?()
    private let menuList = StatusWindows.symbol("CGSGetProcessMenuBarWindowList", MenuList.self)
    private let getRect = StatusWindows.symbol("CGSGetScreenRectForWindow", GetRect.self)
    private var sources = [CGWindowID: ItemSource]()
    private var keys = [CGWindowID: String]()
    private var lastLookup = Date.distantPast
    private var previousIDs = Set<CGWindowID>()

    func frame(_ id: CGWindowID) -> CGRect? {
        var rect = CGRect.zero
        guard let connection, let getRect, getRect(connection, id, &rect) == 0, !rect.isEmpty else { return nil }
        return rect
    }

    private func windows() -> [StatusWindow] {
        guard let connection, let menuList else { return [] }
        var buffer = [UInt32](repeating: 0, count: 2048)
        var count: Int32 = 0
        let capacity = Int32(buffer.count)
        guard menuList(connection, 0, capacity, &buffer, &count) == 0, count > 0, count < capacity else { return [] }
        // CoreGraphics 需要直接存放窗口号的 CFArray，不能传装箱的 NSNumber。
        var values = buffer.prefix(Int(count)).map { UnsafeRawPointer(bitPattern: UInt($0)) }
        guard let ids = CFArrayCreate(nil, &values, Int(count), nil),
              let info = CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]] else { return [] }
        return info.compactMap { entry in
            guard let id = entry[kCGWindowNumber as String] as? UInt32,
                  let owner = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let layer = entry[kCGWindowLayer as String] as? Int32,
                  layer != CGWindowLevelForKey(.mainMenuWindow), let rect = frame(id),
                  rect.height < 100, rect.width > 0 else { return nil }
            return StatusWindow(id: id, frame: rect, owner: owner,
                                title: entry[kCGWindowName as String] as? String ?? "",
                                onScreen: entry[kCGWindowIsOnscreen as String] as? Bool ?? false)
        }
    }

    private func locate(_ item: NSStatusItem, in all: [StatusWindow]) -> StatusWindow? {
        let name = item.autosaveName as String
        if let exact = all.first(where: { $0.title == name }) { return exact }
        guard let window = item.button?.window else { return nil }
        let rect = window.frame.flippedBetweenScreens
        return all.first { w in
            abs(w.frame.midX - rect.midX) < 2 && abs(w.frame.midY - rect.midY) < 3 &&
                abs(w.frame.width - rect.width) < 3
        }
    }

    /// 系统电池不参与管理，其余系统项按模块匹配符号。
    private func symbolForControl(title: String, identifier: String, label: String) -> String? {
        let fields = [title, identifier, label].map {
            $0.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let symbols = [
            (["wifi", "airport", "无线局域网"], "wifi"),
            (["bluetooth", "蓝牙"], "bluetooth"),
            (["spotlight", "聚焦"], "magnifyingglass"),
            (["sound", "volume", "声音", "音量"], "speaker.wave.2.fill"),
            (["display", "显示器"], "display"),
            (["screenmirroring", "屏幕镜像"], "rectangle.on.rectangle"),
            (["nowplaying", "播放中"], "play.circle"),
            (["focus", "donotdisturb", "专注", "勿扰"], "moon.fill"),
            (["vpn"], "lock.shield"),
            (["timemachine", "时间机器"], "clock.arrow.circlepath"),
            (["airdrop", "隔空投送"], "airdrop"),
            (["user", "用户切换"], "person.crop.circle"),
            (["inputmenu", "输入法"], "keyboard"),
            (["siri"], "waveform")
        ]
        for field in fields {
            if field.contains("battery") || field.contains("电池") { return nil }
            for (names, symbol) in symbols where names.contains(where: { field.contains($0) }) {
                if NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil { return symbol }
            }
        }
        return "menubar.rectangle"
    }

    func snapshot(anchor: NSStatusItem, divider: NSStatusItem) async -> BarSnapshot? {
        let all = windows()
        guard let button = locate(anchor, in: all), let split = locate(divider, in: all),
              button.id != split.id, split.frame.midX < button.frame.midX else { return nil }
        let candidates = all.filter {
            $0.id != button.id && $0.id != split.id && abs($0.frame.midY - button.frame.midY) < 6
                && $0.frame.width < 2000
        }.sorted { $0.frame.minX < $1.frame.minX }
        let ids = Set(candidates.map(\.id))
        sources = sources.filter { ids.contains($0.key) }
        keys = keys.filter { ids.contains($0.key) }
        if ids != previousIDs || (sources.count < ids.count && Date().timeIntervalSince(lastLookup) > 20) {
            let pids = NSWorkspace.shared.runningApplications.filter {
                !$0.isTerminated && $0.processIdentifier != getpid()
            }.map(\.processIdentifier)
            let worker = Task.detached(priority: .utility) { ItemSource.read(pids) }
            let entries = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, frame(split.id) == split.frame, frame(button.id) == button.frame else { return nil }
            for w in candidates where frame(w.id) == w.frame {
                if let source = entries.first(where: {
                    abs($0.frame.midX - w.frame.midX) < 2 && abs($0.frame.midY - w.frame.midY) < 3
                }) { sources[w.id] = source }
            }
            previousIDs = ids
            lastLookup = Date()
        }

        var items = [BarItem]()
        let fixed = Set(["clock", "bentobox", "bentobox-0", "controlcenter", "audiovideomodule",
                         "facetime", "screencaptureui", "privacyindicator", "com.apple.menuextra.clock",
                         "com.apple.menuextra.controlcenter", "com.apple.menuextra.battery"])
        for w in candidates {
            let source = sources[w.id]
            let pid = source?.pid ?? w.owner
            let app = NSRunningApplication(processIdentifier: pid)
            let bundle = app?.bundleIdentifier ?? "pid-\(pid)"
            let identifier = source?.identifier ?? ""
            let title = w.title.isEmpty ? identifier : w.title
            let system = ["com.apple.controlcenter", "com.apple.systemuiserver"].contains(bundle.lowercased())
            if fixed.contains(title.lowercased()) || fixed.contains(identifier.lowercased()) { continue }
            let label = source?.label ?? ""
            let symbol = system ? symbolForControl(title: title, identifier: identifier, label: label) : nil
            if system && symbol == nil { continue }
            if system && title.isEmpty && symbol != "wifi" && w.frame.midX > button.frame.midX { continue }
            let isInputSource = bundle.lowercased() == "com.apple.textinputmenuagent"
            let name: String
            if isInputSource {
                name = "输入法"
            } else if symbol == "wifi" {
                name = "Wi-Fi"
            } else if system && !label.isEmpty {
                name = label
            } else if system && title.hasPrefix("Item-") {
                name = w.frame.width > TrayLayout.step ? "菜单栏控制条" : "菜单栏图标"
            } else {
                name = system && !title.isEmpty ? title : app?.localizedName ?? title
            }
            let base = bundle + "/" + (identifier.isEmpty ? title : identifier)
            if keys[w.id] == nil {
                var key = base
                var index = 1
                while keys.values.contains(key) {
                    index += 1
                    key = base + "#\(index)"
                }
                keys[w.id] = key
            }
            // 系统宿主会托管互不相关的图标，不能仅按窗口所属进程合并。
            let groupPID = system ? nil : source?.pid
            items.append(BarItem(window: w, pid: pid, groupPID: groupPID, key: keys[w.id] ?? base,
                                 name: name.isEmpty ? "菜单栏图标" : name, systemSymbol: isInputSource ? "keyboard" : symbol,
                                 isInputSource: isInputSource,
                                 pinned: w.frame.midX > split.frame.midX))
        }
        return BarSnapshot(anchor: button, divider: split, items: items)
    }
}

/// 仅截取单个状态项窗口。离屏窗口无法用显示器区域截图获得，旧接口不可用时回退到应用图标。
nonisolated enum IconCapture {
    private typealias Capture = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?

    static func images(_ windows: [StatusWindow]) -> [CGWindowID: CGImage] {
        guard Permissions().granted,
              let address = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImageFromArray") else { return [:] }
        let capture = unsafeBitCast(address, to: Capture.self)
        let options: CGWindowImageOption = [.boundsIgnoreFraming, .bestResolution]
        var images = [CGWindowID: CGImage]()
        for window in windows {
            if Task.isCancelled { break }
            var value = UnsafeRawPointer(bitPattern: UInt(window.id))
            guard let ids = CFArrayCreate(nil, &value, 1, nil) else { continue }
            // 部分离屏窗口在指定屏幕区域时返回透明图片，改用窗口自身的完整边界。
            for bounds in [window.frame, CGRect.null] {
                guard let image = capture(bounds, ids, options.rawValue)?.takeRetainedValue(),
                      image.width > 1, image.height > 1, isVisible(image) else { continue }
                images[window.id] = image
                break
            }
        }
        return images
    }

    private static func isVisible(_ image: CGImage) -> Bool {
        // 保留整条的采样宽度，避免把稀疏的播放按钮压缩成透明像素。
        let width = min(image.width, 1024)
        var pixels = [UInt8](repeating: 0, count: width * 24 * 4)
        return pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: 24, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue |
                                              CGBitmapInfo.byteOrder32Big.rawValue) else { return true }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: 24))
            return stride(from: 3, to: bytes.count, by: 4).contains { bytes[$0] > 20 }
        }
    }
}
