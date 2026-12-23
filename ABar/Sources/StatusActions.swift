import AppKit
import ApplicationServices

/// 只在用户点击后查询当前状态项。跨线程传递菜单内容和索引，执行前重新核对元素。
nonisolated struct StatusActions: Sendable {
    enum Result: Sendable {
        case sent, unsupported, changed, unconfirmed
    }

    struct Entry: Sendable {
        let title: String
        let enabled: Bool
        let marked: Bool
        let role: String
        let path: [Int]
        let children: [Entry]
    }

    struct Choices: Sendable {
        var menu = [Entry]()
        var buttons = [Entry]()
        var pressRoot = false
    }

    let pid: pid_t
    let owner: pid_t
    let frame: CGRect

    private func root() -> AXUIElement? {
        for process in pid == owner ? [pid] : [pid, owner] {
            for element in ItemSource.extras(process) {
                guard !Task.isCancelled else { return nil }
                guard let rect = ItemSource.bounds(of: element),
                      ItemSource.matches(rect, frame) else { continue }
                return element
            }
        }
        return nil
    }

    private func supports(_ element: AXUIElement, _ action: String) -> Bool {
        var names: CFArray?
        return AXUIElementCopyActionNames(element, &names) == .success &&
            (names as? [String])?.contains(action) == true
    }

    private func children(_ element: AXUIElement) -> [AXUIElement] {
        ItemSource.attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }

    private func title(_ element: AXUIElement) -> String {
        for key in [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute] {
            if let value = ItemSource.attribute(element, key) as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return value }
        }
        return ""
    }

    /// 限制跨进程读取的深度、节点数和时间。只遍历图标自己的子树，不读取应用主菜单。
    func choices() -> Choices {
        guard let root = root() else { return Choices() }
        var result = Choices()
        result.pressRoot = supports(root, kAXPressAction)
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(650))
        var remaining = 160
        func visit(_ parent: AXUIElement, path: [Int], inMenu: Bool) -> [Entry] {
            guard path.count < 10, remaining > 0, !Task.isCancelled, ContinuousClock.now < deadline else { return [] }
            var entries = [Entry]()
            for (index, child) in children(parent).enumerated() {
                guard remaining > 0, !Task.isCancelled, ContinuousClock.now < deadline else { break }
                remaining -= 1
                AXUIElementSetMessagingTimeout(child, 0.06)
                guard let role = ItemSource.attribute(child, kAXRoleAttribute) as? String else { continue }
                let next = path + [index]
                if role == kAXMenuRole {
                    entries += visit(child, path: next, inMenu: true)
                    continue
                }
                let isItem = role == kAXMenuItemRole
                let isButton = [kAXButtonRole, kAXMenuButtonRole, kAXPopUpButtonRole,
                                kAXCheckBoxRole, kAXRadioButtonRole].contains(role)
                let name = isItem || isButton ? title(child) : ""
                if role == "AXSeparator" || (isItem && name.isEmpty) {
                    if inMenu, entries.last?.title.isEmpty == false {
                        entries.append(Entry(title: "", enabled: false, marked: false,
                                             role: role, path: next, children: []))
                    }
                    continue
                }
                if !isItem && !isButton {
                    entries += visit(child, path: next, inMenu: inMenu)
                    continue
                }
                let submenu = visit(child, path: next, inMenu: inMenu || isItem)
                if !isItem && !submenu.isEmpty {
                    entries += submenu
                    continue
                }
                guard !name.isEmpty else { continue }
                let enabled = ItemSource.attribute(child, kAXEnabledAttribute) as? Bool ?? true
                let marked = ItemSource.attribute(child, kAXMenuItemMarkCharAttribute) as? String ?? ""
                let canSelect = !submenu.isEmpty || supports(child, kAXPressAction)
                let entry = Entry(title: name, enabled: enabled && canSelect, marked: !marked.isEmpty,
                                  role: role, path: next, children: submenu)
                if isItem || inMenu { entries.append(entry) }
                else { result.buttons.append(entry) }
            }
            if entries.last?.title.isEmpty == true { entries.removeLast() }
            return entries
        }
        let menu = visit(root, path: [], inMenu: false)
        result.menu = menu
        return result
    }

    func perform(_ action: String, entry: Entry? = nil) -> Result {
        guard let root = root() else { return entry == nil ? .unsupported : .changed }
        var target = root
        if let entry {
            for index in entry.path {
                guard !Task.isCancelled, ItemSource.attribute(target, kAXEnabledAttribute) as? Bool != false else {
                    return .changed
                }
                let nodes = children(target)
                guard nodes.indices.contains(index) else { return .changed }
                target = nodes[index]
                AXUIElementSetMessagingTimeout(target, 0.06)
            }
            guard entry.enabled, entry.children.isEmpty, title(target) == entry.title,
                  ItemSource.attribute(target, kAXRoleAttribute) as? String == entry.role else { return .changed }
        }
        guard supports(target, action) else { return .unsupported }
        guard ItemSource.attribute(target, kAXEnabledAttribute) as? Bool != false,
              let rect = ItemSource.bounds(of: root), ItemSource.matches(rect, frame),
              !Task.isCancelled, Permissions().granted else { return .changed }
        AXUIElementSetMessagingTimeout(target, 0.45)
        switch AXUIElementPerformAction(target, action as CFString) {
        case .success: return .sent
        case .actionUnsupported, .notImplemented: return .unsupported
        case .invalidUIElement: return .changed
        default: return .unconfirmed
        }
    }
}

/// 仅用户选择叶子菜单项后才执行对应的辅助功能动作。
final class StatusActionMenu: NSObject {
    enum Selection {
        case cancelled, original, entry(StatusActions.Entry)
    }

    private var selected = Selection.cancelled

    func show(_ entries: [StatusActions.Entry], from view: NSView) -> Selection {
        let menu = build(entries)
        menu.addItem(.separator())
        menu.addItem(withTitle: "打开原菜单…", action: #selector(original), keyEquivalent: "").target = self
        menu.popUp(positioning: nil, at: NSPoint(x: view.bounds.minX, y: view.bounds.minY - 2), in: view)
        return selected
    }

    private func build(_ entries: [StatusActions.Entry]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries {
            if entry.title.isEmpty {
                menu.addItem(.separator())
                continue
            }
            let item = menu.addItem(withTitle: entry.title, action: nil, keyEquivalent: "")
            item.isEnabled = entry.enabled
            item.state = entry.marked ? .on : .off
            if entry.children.isEmpty {
                item.representedObject = entry
                item.target = self
                item.action = #selector(selectEntry(_:))
            } else {
                item.submenu = build(entry.children)
            }
        }
        return menu
    }

    @objc private func selectEntry(_ sender: NSMenuItem) {
        if let entry = sender.representedObject as? StatusActions.Entry { selected = .entry(entry) }
    }

    @objc private func original() { selected = .original }
}
