import AppKit
import ApplicationServices

/// 移动和点击始终串行。抬起事件与按下事件成对发送，避免取消时留下拖动状态。
final class StatusInteraction {
    let windows = StatusWindows()
    private let source = CGEventSource(stateID: .hidSystemState)
    private let moveTag = (Int64(getpid()) << 32) | 0x41424152

    /// 系统转发的移动事件可能在松手后才到达，不能只靠面板的拖动状态过滤。
    func isMoveEvent(_ event: NSEvent) -> Bool {
        event.cgEvent?.getIntegerValueField(.eventSourceUserData) == moveTag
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
        if moving {
            guard let windowField = CGEventField(rawValue: 0x33) else { return nil }
            event.setIntegerValueField(.eventSourceUserData, value: moveTag)
            event.setIntegerValueField(windowField, value: Int64(target))
        } else {
            event.setIntegerValueField(.mouseEventClickState, value: 1)
        }
        return event
    }

    /// 系统托管的部分图标需要会话事件。只在指针被本次事件带到模拟坐标时立即还原。
    private func postMove(_ event: CGEvent, to pid: pid_t, viaSession: Bool) {
        let original = viaSession ? CGEvent(source: nil)?.location : nil
        if viaSession { event.post(tap: .cgSessionEventTap) }
        event.postToPid(pid)
        guard let original, let current = CGEvent(source: nil)?.location, current != original,
              abs(current.x - event.location.x) < 1, abs(current.y - event.location.y) < 1 else { return }
        CGWarpMouseCursorPosition(original)
    }

    /// 收到系统实际布局更新后才返回成功。菜单栏从右向左布局，跨过目标时要补回自身宽度。
    func move(_ item: BarItem, nextTo target: StatusWindow, after: Bool) async -> Bool {
        guard item.id != target.id else { return false }
        for attempt in 0..<2 {
            guard !Task.isCancelled, Permissions().granted, NSEvent.pressedMouseButtons == 0,
                  let from = windows.frame(item.id), let to = windows.frame(target.id) else { return false }
            let edge = after ? to.maxX : to.minX
            if abs((after ? from.minX : from.maxX) - edge) <= 2 { return true }
            let movingRight = from.midX < to.midX
            let start = CGPoint(x: edge + (movingRight ? 0 : (after ? 1 : -1)), y: to.minY)
            let end = CGPoint(x: edge - (movingRight ? from.width : 0), y: to.minY)
            guard windows.frame(item.id) == from, windows.frame(target.id) == to,
                  let down = event(.leftMouseDown, at: start, target: item.id, pid: item.pid, moving: true),
                  let up = event(.leftMouseUp, at: end, target: target.id, pid: item.pid, moving: true) else { return false }
            postMove(down, to: item.pid, viaSession: attempt > 0)
            // 等系统开始处理这次拖动后再松开。取消也必须发出配对的抬起事件。
            for _ in 0..<16 {
                try? await Task.sleep(for: .milliseconds(8))
                if Task.isCancelled || windows.frame(item.id) != from { break }
            }
            postMove(up, to: item.pid, viaSession: attempt > 0)
            for _ in 0..<14 {
                if Task.isCancelled { return false }
                try? await Task.sleep(for: .milliseconds(20))
                guard let a = windows.frame(item.id), let b = windows.frame(target.id) else { return false }
                if abs(after ? a.minX - b.maxX : a.maxX - b.minX) <= 2 { return true }
            }
        }
        return false
    }

    /// 换歌导致尺寸变化时放弃旧坐标，防止误触相邻按钮。
    private func hit(_ item: BarItem, at relative: CGPoint) -> (CGRect, CGPoint)? {
        guard Permissions().granted, !Task.isCancelled, let rect = windows.frame(item.id),
              rect.size == item.window.frame.size,
              (0...1).contains(relative.x), (0...1).contains(relative.y) else { return nil }
        let point = CGPoint(x: rect.minX + min(rect.width - 0.5, max(0.5, rect.width * relative.x)),
                            y: rect.minY + min(rect.height - 0.5, max(0.5, rect.height * relative.y)))
        return (rect, point)
    }

    func activate(_ item: BarItem, right: Bool, at relative: CGPoint) async -> ItemSource.ActionResult {
        guard let (rect, point) = hit(item, at: relative) else { return .changed }
        let pid = item.pid
        let wide = rect.width > TrayLayout.step
        let worker = Task.detached(priority: .userInitiated) {
            ItemSource.activate(pid: pid, frame: rect, point: point, wide: wide, right: right)
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    /// 临时移出后按真实窗口的新位置还原点击点。
    func click(_ item: BarItem, right: Bool, at relative: CGPoint, divider: CGWindowID) async -> Bool {
        guard let (rect, point) = hit(item, at: relative), let split = windows.frame(divider) else { return false }
        let location = CGPoint(x: point.x, y: rect.flippedBetweenScreens.maxY - (point.y - rect.minY))
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, item.id) as? [[String: Any]]
        guard rect.minX >= split.maxX - 2, info?.first?[kCGWindowIsOnscreen as String] as? Bool == true,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(location) }),
              point.x >= (screen.auxiliaryTopRightArea?.minX ?? screen.frame.minX) else {
            guard !right, rect.width > TrayLayout.step else { return false }
            return await activate(item, right: right, at: relative) == .performed
        }
        guard windows.frame(item.id) == rect else { return false }
        guard let down = event(right ? .rightMouseDown : .leftMouseDown, at: point,
                               target: item.id, pid: item.pid, moving: false),
              let up = event(right ? .rightMouseUp : .leftMouseUp, at: point,
                             target: item.id, pid: item.pid, moving: false) else { return false }
        down.post(tap: .cgSessionEventTap)
        up.post(tap: .cgSessionEventTap)
        return true
    }

    /// 跟踪原菜单和弹窗的窗口号，避免选菜单的过程中把原图标移走。
    func openMenus(for item: BarItem) -> Set<CGWindowID> {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(list.compactMap { entry -> CGWindowID? in
            guard let id = entry[kCGWindowNumber as String] as? CGWindowID, id != item.id,
                  let pid = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let level = entry[kCGWindowLayer as String] as? Int32,
                  let bounds = entry[kCGWindowBounds as String] as? [String: Any],
                  let height = bounds["Height"] as? CGFloat, height > 12,
                  level == CGWindowLevelForKey(.popUpMenuWindow) ||
                    (level > CGWindowLevelForKey(.normalWindow) && height > 40 &&
                        (pid == item.pid || pid == item.window.owner)) else { return nil }
            return id
        })
    }
}
