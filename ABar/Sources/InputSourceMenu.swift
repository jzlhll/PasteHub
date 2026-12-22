import AppKit
import Carbon

/// 在点中的图标旁列出系统已启用的键盘输入源，不移动输入法状态项。
final class InputSourceMenu: NSObject {
    enum Result {
        case cancelled, selected, failed, original
    }

    private var result = Result.cancelled
    private var sources = [TISInputSource]()

    func show(from view: NSView) -> Result {
        let filter: [String: Any] = [
            kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
            kTISPropertyInputSourceIsSelectCapable as String: true
        ]
        guard let enabled = TISCreateInputSourceList(filter as CFDictionary, false)?
            .takeRetainedValue() as? [TISInputSource] else { return .original }
        sources = enabled
        let menu = NSMenu()
        for (index, source) in sources.enumerated() {
            guard let name = property(source, kTISPropertyLocalizedName) as? String, !name.isEmpty else { continue }
            let item = menu.addItem(withTitle: name, action: #selector(selectSource(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.state = property(source, kTISPropertyInputSourceIsSelected) as? Bool == true ? .on : .off
        }
        guard !menu.items.isEmpty else { return .original }
        menu.addItem(.separator())
        menu.addItem(withTitle: "打开原菜单…", action: #selector(openOriginal), keyEquivalent: "").target = self
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.minX, y: view.bounds.minY - 2), in: view)
        return result
    }

    private func property(_ source: TISInputSource, _ key: CFString) -> AnyObject? {
        guard let value = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(value).takeUnretainedValue()
    }

    @objc private func selectSource(_ sender: NSMenuItem) {
        guard sources.indices.contains(sender.tag), Permissions().granted else { return }
        result = TISSelectInputSource(sources[sender.tag]) == noErr ? .selected : .failed
    }

    @objc private func openOriginal() {
        result = .original
    }
}
