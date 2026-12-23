import AppKit

/// 常驻区和收纳区共用同一排版结果，拖放也使用实际的图标边界。
struct TrayLayout {
    static let step: CGFloat = 40
    let width: CGFloat
    let pinned: Section
    let hidden: Section

    struct Section {
        let top: CGFloat
        let frames: [CGRect]
        var bottom: CGFloat { frames.last?.maxY ?? top + TrayLayout.step }

        func insertion(at point: CGPoint) -> (index: Int, marker: CGPoint) {
            let y = max(top, min(bottom - 1, point.y))
            var end = CGPoint(x: 0, y: top)
            for (index, rect) in frames.enumerated() where rect.minY <= y && y < rect.maxY {
                if point.x < rect.midX {
                    return (index, rect.origin)
                }
                end = CGPoint(x: rect.maxX, y: rect.minY)
                if index + 1 == frames.count || frames[index + 1].minY != rect.minY {
                    return (index + 1, end)
                }
            }
            return (frames.count, end)
        }
    }

    init(pinned: [BarItem], hidden: [BarItem], speeds: [ItemSource.SpeedTarget: String]) {
        // 两个分区固定共用五列，网速文字只加宽所在列。
        var widths = [CGFloat](repeating: Self.step, count: 5)
        for items in [pinned, hidden] {
            for (index, item) in items.enumerated() where speeds[item.speedTarget] != nil {
                let column = index % widths.count
                widths[column] = max(widths[column], min(112, max(88, item.window.frame.width)))
            }
        }
        width = widths.reduce(0, +)

        func section(_ items: [BarItem], top: CGFloat) -> Section {
            var x: CGFloat = 0
            let frames = items.indices.map { index in
                let column = index % widths.count
                if column == 0 { x = 0 }
                let y = top + CGFloat(index / widths.count) * Self.step
                let frame = CGRect(x: x, y: y, width: widths[column], height: Self.step)
                x += frame.width
                return frame
            }
            return Section(top: top, frames: frames)
        }

        let first = section(pinned, top: 22)
        self.pinned = first
        self.hidden = section(hidden, top: first.bottom + 22)
    }
}
