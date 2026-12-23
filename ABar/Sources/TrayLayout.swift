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

    /// 相邻且能确认来自同一应用的多个状态项尽量同行，各自保留独立的事件目标。
    private struct Run {
        let widths: [CGFloat]
        let width: CGFloat
    }

    private static func runs(_ items: [BarItem], normalWidth: CGFloat, limit: CGFloat,
                             speeds: [ItemSource.SpeedTarget: String]) -> [Run] {
        func itemWidth(_ item: BarItem) -> CGFloat {
            speeds[item.speedTarget] == nil ? step : min(112, max(88, item.window.frame.width))
        }
        var runs = [Run]()
        var start = 0
        while start < items.count {
            var end = start + 1
            var width = itemWidth(items[start])
            var widths = [width]
            var hasWideItem = width > step
            if let pid = items[start].groupPID {
                while end < items.count, items[end].groupPID == pid {
                    let next = itemWidth(items[end])
                    hasWideItem = hasWideItem || next > step
                    if width + next > (hasWideItem ? limit : normalWidth) { break }
                    widths.append(next)
                    width += next
                    end += 1
                }
            }
            runs.append(Run(widths: widths, width: width))
            start = end
        }
        return runs
    }

    init(pinned: [BarItem], hidden: [BarItem], columns: Int, maximumWidth: CGFloat,
         speeds: [ItemSource.SpeedTarget: String]) {
        let normalWidth = min(maximumWidth, CGFloat(columns) * Self.step)
        let upper = Self.runs(pinned, normalWidth: normalWidth, limit: maximumWidth, speeds: speeds)
        let lower = Self.runs(hidden, normalWidth: normalWidth, limit: maximumWidth, speeds: speeds)
        let widest = (upper + lower).map(\.width).max() ?? 0
        let contentWidth = min(maximumWidth, max(normalWidth, ceil(widest)))
        width = contentWidth

        func section(_ runs: [Run], top: CGFloat) -> Section {
            var frames = [CGRect]()
            var x: CGFloat = 0
            var y = top
            for run in runs {
                if x > 0 && x + run.width > normalWidth {
                    y += Self.step
                    x = 0
                }
                // 超过常规列宽的网速项独占一行，不增加普通图标的列数。
                let rowWidth = run.width > normalWidth ? min(run.width, contentWidth) : normalWidth
                let inset = (contentWidth - rowWidth) / 2
                for length in run.widths {
                    let w = min(contentWidth, length)
                    frames.append(CGRect(x: inset + x, y: y, width: w, height: Self.step))
                    x += w
                }
            }
            return Section(top: top, frames: frames)
        }

        let first = section(upper, top: 22)
        self.pinned = first
        self.hidden = section(lower, top: first.bottom + 22)
    }
}
