import AppKit
import ApplicationServices

/// 移动和点击始终串行。抬起事件与按下事件成对发送，避免取消时留下拖动状态。
final class StatusInteraction {
    let windows = StatusWindows()
    private let source = CGEventSource(stateID: .hidSystemState)
    private let eventTag = (Int64(getpid()) << 32) | 0x41424152

    /// 系统可能延迟转发模拟拖动和点击，不能把它们当成用户在面板外点按。
    func isSyntheticEvent(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == eventTag
    }

    private func event(_ type: CGEventType, at point: CGPoint, target: CGWindowID,
                       pid: pid_t, moving: Bool) -> CGEvent? {
        let right = type == .rightMouseDown || type == .rightMouseUp
        guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: right ? .right : .left) else { return nil }
        event.flags = moving && type == .leftMouseDown ? .maskCommand : []
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(target))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(target))
        event.setIntegerValueField(.eventSourceUserData, value: eventTag)
        if moving {
            guard let windowField = CGEventField(rawValue: 0x33) else { return nil }
            event.setIntegerValueField(windowField, value: Int64(target))
        } else {
            event.setIntegerValueField(.mouseEventClickState, value: 1)
        }
        return event
    }

    /// 仅可见区域内的布局重试允许会话事件，且只还原被模拟事件带走的指针。
    private func postMove(_ event: CGEvent, to pid: pid_t, viaSession: Bool) {
        let original = viaSession ? CGEvent(source: nil)?.location : nil
        if viaSession { event.post(tap: .cgSessionEventTap) }
        event.postToPid(pid)
        guard let original, let current = CGEvent(source: nil)?.location, current != original,
              abs(current.x - event.location.x) < 1, abs(current.y - event.location.y) < 1 else { return }
        CGWarpMouseCursorPosition(original)
    }

    enum MoveMode {
        case layout, visibleRetry
    }

    /// 收到系统实际布局更新后才返回成功。菜单栏从右向左布局，跨过目标时要补回自身宽度。
    func move(_ item: BarItem, nextTo target: StatusWindow, after: Bool, mode: MoveMode = .layout) async -> Bool {
        guard item.id != target.id else { return false }
        let attempts = mode == .visibleRetry ? 1...1 : 0...1
        for attempt in attempts {
            guard !Task.isCancelled, Permissions().granted, NSEvent.pressedMouseButtons == 0,
                  let from = windows.frame(item.id), let to = windows.frame(target.id) else { return false }
            let edge = after ? to.maxX : to.minX
            if abs((after ? from.minX : from.maxX) - edge) <= 2 { return true }
            let movingRight = from.midX < to.midX
            let start = CGPoint(x: edge + (movingRight ? 0 : (after ? 1 : -1)), y: to.minY)
            let end = CGPoint(x: edge - (movingRight ? from.width : 0), y: to.minY)
            // 仅在同一屏幕的可见菜单栏内重试，绝不向会话投递屏幕外坐标。
            let viaSession = attempt > 0 && NSScreen.screens.contains {
                let screen = $0.frame.flippedBetweenScreens
                let left = $0.auxiliaryTopRightArea?.minX ?? screen.minX
                return screen.contains(start) && screen.contains(end) && min(start.x, end.x) >= left
            }
            if mode == .visibleRetry && !viaSession { return false }
            let pid = attempt == 0 || viaSession ? item.pid : item.window.owner
            if attempt > 0 && !viaSession && pid == item.pid { return false }
            guard windows.frame(item.id) == from, windows.frame(target.id) == to,
                  let down = event(.leftMouseDown, at: start, target: item.id, pid: pid, moving: true),
                  let up = event(.leftMouseUp, at: end, target: target.id, pid: pid, moving: true) else { return false }
            postMove(down, to: pid, viaSession: viaSession)
            // 等系统开始处理这次拖动后再松开。取消也必须发出配对的抬起事件。
            for _ in 0..<16 {
                try? await Task.sleep(for: .milliseconds(8))
                if Task.isCancelled || windows.frame(item.id) != from { break }
            }
            postMove(up, to: pid, viaSession: viaSession)
            for _ in 0..<14 {
                if Task.isCancelled { return false }
                try? await Task.sleep(for: .milliseconds(20))
                guard let a = windows.frame(item.id), let b = windows.frame(target.id) else { return false }
                if abs(after ? a.minX - b.maxX : a.maxX - b.minX) <= 2 { return true }
            }
        }
        return false
    }

    private func currentFrame(_ item: BarItem) -> CGRect? {
        guard Permissions().granted, !Task.isCancelled, let rect = windows.frame(item.id),
              rect.size == item.window.frame.size else { return nil }
        return rect
    }

    func access<T: Sendable>(_ item: BarItem, _ action: @escaping @Sendable (StatusActions) -> T) async -> T? {
        guard let rect = currentFrame(item), rect == item.window.frame else { return nil }
        let source = StatusActions(pid: item.pid, owner: item.window.owner, frame: rect)
        let worker = Task.detached(priority: .userInitiated) { action(source) }
        let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, windows.frame(item.id) == rect else { return nil }
        return result
    }

    func isVisible(_ item: BarItem, divider: CGWindowID) -> Bool {
        guard let rect = windows.frame(item.id), let split = windows.frame(divider),
              rect.minX >= split.maxX - 2 else { return false }
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, item.id) as? [[String: Any]]
        let location = rect.flippedBetweenScreens
        return info?.first?[kCGWindowOwnerPID as String] as? pid_t == item.window.owner &&
            info?.first?[kCGWindowIsOnscreen as String] as? Bool == true && NSScreen.screens.contains {
                $0.frame.intersects(location) && location.maxX > ($0.auxiliaryTopRightArea?.minX ?? $0.frame.minX)
            }
    }

    /// 面板中的普通图标对应原状态项中心，宽控制条由用户在系统菜单栏直接操作。
    func click(_ item: BarItem, right: Bool, divider: CGWindowID) -> Bool {
        guard NSEvent.pressedMouseButtons == 0, let rect = currentFrame(item),
              isVisible(item, divider: divider), rect.width <= TrayLayout.step else { return false }
        let point = CGPoint(x: rect.midX, y: rect.midY)
        let location = CGPoint(x: rect.midX, y: rect.flippedBetweenScreens.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(location) }),
              point.x >= (screen.auxiliaryTopRightArea?.minX ?? screen.frame.minX),
              windows.frame(item.id) == rect else { return false }
        guard let down = event(right ? .rightMouseDown : .leftMouseDown, at: point,
                               target: item.id, pid: item.pid, moving: false),
              let up = event(right ? .rightMouseUp : .leftMouseUp, at: point,
                             target: item.id, pid: item.pid, moving: false) else { return false }
        // 托管图标需要系统分发鼠标事件。只发一对，结果由外层核对弹窗。
        let original = CGEvent(source: nil)?.location
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        if let original, CGEvent(source: nil)?.location == point {
            CGWarpMouseCursorPosition(original)
        }
        return true
    }

    /// 跟踪原菜单和弹窗的窗口号，避免选菜单的过程中把原图标移走。
    func visibleWindows(for item: BarItem, processes: Set<pid_t>,
                        includeNormal: Bool = false) -> [CGWindowID: CGRect] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]] ?? []
        var menus = [CGWindowID: CGRect]()
        let displays = NSScreen.screens.map { $0.frame.flippedBetweenScreens }
        let minimumLevel = CGWindowLevelForKey(.normalWindow) + (includeNormal ? 0 : 1)
        for entry in list {
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID, id != item.id,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t, pid != getpid(),
                  let level = entry[kCGWindowLayer as String] as? Int32,
                  let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary), rect.height > 12,
                  processes.contains(pid),
                  (entry[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0,
                  displays.contains(where: { $0.intersects(rect) }),
                  level == CGWindowLevelForKey(.popUpMenuWindow) ||
                    (level >= minimumLevel && rect.height > 40) else { continue }
            menus[id] = rect
        }
        return menus
    }
}
