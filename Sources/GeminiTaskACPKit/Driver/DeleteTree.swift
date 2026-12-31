import Foundation

/// AX reads are injected so the production traversal can run against a synthetic tree.
struct DeleteTree<Node: Equatable> {
    let window: Node
    let role: (Node) -> String
    let parent: (Node) -> Node?
    let windowConsistent: (Node) -> Bool
    let identifier: (Node) -> String
    let title: (Node) -> String
    let description: (Node) -> String
    let identifierRead: ((Node) -> AXStringRead)?
    let titleRead: ((Node) -> AXStringRead)?
    let descriptionRead: ((Node) -> AXStringRead)?
    let children: (Node) -> [Node]?
    let sheets: (Node) -> [Node]?
    let enabled: (Node) -> Bool
    let titleMatches: (Node) -> Bool

    init(
        window: Node,
        role: @escaping (Node) -> String,
        parent: @escaping (Node) -> Node?,
        windowConsistent: @escaping (Node) -> Bool,
        identifier: @escaping (Node) -> String,
        title: @escaping (Node) -> String,
        description: @escaping (Node) -> String,
        identifierRead: ((Node) -> AXStringRead)? = nil,
        titleRead: ((Node) -> AXStringRead)? = nil,
        descriptionRead: ((Node) -> AXStringRead)? = nil,
        children: @escaping (Node) -> [Node]?,
        sheets: @escaping (Node) -> [Node]?,
        enabled: @escaping (Node) -> Bool,
        titleMatches: @escaping (Node) -> Bool
    ) {
        self.window = window
        self.role = role
        self.parent = parent
        self.windowConsistent = windowConsistent
        self.identifier = identifier
        self.title = title
        self.description = description
        self.identifierRead = identifierRead
        self.titleRead = titleRead
        self.descriptionRead = descriptionRead
        self.children = children
        self.sheets = sheets
        self.enabled = enabled
        self.titleMatches = titleMatches
    }

    private func idRead(_ node: Node) -> AXStringRead {
        identifierRead?(node) ?? .ok(identifier(node))
    }

    private func titleField(_ node: Node) -> AXStringRead {
        titleRead?(node) ?? .ok(title(node))
    }

    private func descriptionField(_ node: Node) -> AXStringRead {
        descriptionRead?(node) ?? .ok(description(node))
    }

    private func trustedMenuMatch(_ node: Node) -> Bool? {
        guard let id = axStringReadValue(idRead(node)),
              let title = axStringReadValue(titleField(node)),
              let desc = axStringReadValue(descriptionField(node)) else { return nil }
        return GeminiUICatalog.isDeleteMenuItem(identifier: id, title: title, description: desc)
    }

    private func trustedConfirmMatch(_ node: Node) -> Bool? {
        guard let id = axStringReadValue(idRead(node)),
              let title = axStringReadValue(titleField(node)),
              let desc = axStringReadValue(descriptionField(node)) else { return nil }
        return GeminiUICatalog.isDeleteConfirmButton(identifier: id, title: title, description: desc)
    }

    private func belongs(_ child: Node, to owner: Node) -> Bool {
        var node = child
        for _ in 0..<32 {
            guard windowConsistent(node), let next = parent(node) else { return false }
            if next == owner { return true }
            let kind = role(next)
            switch kind {
            case "", "AXWindow", "AXApplication", "AXDialog", "AXSheet", "AXMenu", "AXButton":
                return false
            default:
                guard next != window, kind != "AXRow" || (role(child) == "AXButton" && owner == window),
                      let ancestorID = axStringReadValue(idRead(next)), !ancestorID.hasPrefix(SidebarLocate.sidebarConversationPrefix) else { return false }
            }
            node = next
        }
        return false
    }

    func snapshot(
        root: Node,
        row: Node,
        uuid: String,
        aliases: Set<String>,
        preflight: () -> Bool,
        registry: () -> Bool = { true },
        pin: () -> Bool
    ) -> DeleteControlFlow<Node>? {
        let prefix = SidebarLocate.sidebarConversationPrefix
        func matches() -> Bool {
            guard let id = axStringReadValue(idRead(row)) else { return false }
            return id.hasPrefix(prefix) && ChatIDNormalizer.idsMatch(String(id.dropFirst(prefix.count)), uuid)
        }
        guard preflight(), matches() else { return nil }
        var rows = [Node](), menus = [Node](), dialogs = [Node]()
        var actions = [Node](), confirms = [Node]()
        var budget = 4096
        func add(_ node: Node, _ list: inout [Node]) {
            if !list.contains(node) { list.append(node) }
        }
        func scan(_ node: Node, depth: Int, inMenu: Bool, inSheet: Bool) -> Bool {
            guard depth <= 32, budget > 0 else { return false }
            budget -= 1
            let kind = role(node)
            guard !kind.isEmpty, kind != "AXDialog" else { return false }
            if kind == "AXMenuBar" { return true }
            if kind == "AXMenu" { add(node, &menus) }
            if kind == "AXSheet" {
                if dialogs.contains(node) { return true }
                dialogs.append(node)
            }
            if kind == "AXWindow" {
                guard let attached = sheets(node) else { return false }
                for sheet in attached {
                    guard role(sheet) == "AXSheet", scan(sheet, depth: depth + 1, inMenu: false, inSheet: false) else { return false }
                }
            }
            if kind == "AXButton" {
                if let id = axStringReadValue(idRead(node)) {
                    if id.hasPrefix(prefix), SidebarLocate.sidebarButtonMatches(identifier: id, candidateIDs: aliases) {
                        guard belongs(node, to: window) else { return false }
                        add(node, &rows)
                    }
                } else {
                    return false
                }
                if inSheet {
                    switch trustedConfirmMatch(node) {
                    case .some(true): add(node, &confirms)
                    case .some(false): break
                    case .none: return false
                    }
                }
            }
            if inMenu, kind == "AXMenuItem" {
                switch trustedMenuMatch(node) {
                case .some(true): add(node, &actions)
                case .some(false): break
                case .none: return false
                }
            }
            guard let list = children(node) else { return false }
            return list.allSatisfy { scan($0, depth: depth + 1, inMenu: inMenu || kind == "AXMenu",
                                          inSheet: inSheet || kind == "AXSheet") }
        }
        guard scan(root, depth: 0, inMenu: false, inSheet: false) else { return nil }
        let result = DeleteControlFlow<Node>.resolve(row: row, window: window, rows: rows, menus: menus,
            sheets: dialogs, actions: actions, confirms: confirms, belongs: belongs,
            enabled: enabled, titleMatches: titleMatches)
        // Resolve includes the recursive title scan. Only inspect pinned references after the DB check.
        guard registry(), role(row) == "AXButton", belongs(row, to: window) else { return nil }
        switch result {
        case .menu(let menu, let item):
            guard role(menu) == "AXMenu", role(item) == "AXMenuItem", enabled(item),
                  trustedMenuMatch(item) == true, belongs(item, to: menu), belongs(menu, to: row) else { return nil }
        case .sheet(let sheet, let button):
            guard role(sheet) == "AXSheet", role(button) == "AXButton", enabled(button),
                  trustedConfirmMatch(button) == true, belongs(button, to: sheet), belongs(sheet, to: window) else { return nil }
        default: break
        }
        guard matches(), pin() else { return nil }
        return result
    }
}