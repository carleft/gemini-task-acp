import Foundation

struct DeleteGate {
    let target: ChatBinding
    let check: () -> Bool
    let begin: () -> Bool
    let rollback: () -> Bool

    // A database read can block. Check the entire registry group after it returns.
    func validate(_ uuid: String, lookup: (String) throws -> ChatBinding) -> Bool {
        target.uuid == uuid && (try? lookup(uuid)) == target && check()
    }
}

enum DeleteControlFlow<Node: Equatable>: Equatable {
    case empty
    case loadingMenu(Node)
    case loadingSheet(Node)
    case menu(Node, Node)
    case sheet(Node, Node)

    static func restore(original: Node, current: () -> Node?, scroll: () -> Void, collapse: () -> Void) {
        guard current() == original else { return }
        scroll()
        if current() == original { collapse() }
    }

    // Both submit and deletion may encounter a previous process's sheet.
    // The only action available here is AXCancel on the sheet itself.
    static func clearOrphan(read: @escaping () -> [Node]?, owned: (Node) -> Bool, cancel: (Node) -> Void,
                            wait: (() -> Bool) -> Bool) -> Bool {
        guard let sheets = read() else { return false }
        guard let sheet = sheets.first else { return true }
        guard sheets.count == 1, owned(sheet), read() == sheets else { return false }
        cancel(sheet)
        return wait {
            guard let again = read() else { return false }
            return again.isEmpty
        }
    }

    static func run(
        snapshot: @escaping () -> Self?, cancellationSnapshot: (() -> Self?)? = nil, show: () -> Void,
        wait: (TimeInterval, () -> Bool) -> Void,
        valid: () -> Bool, begin: () -> Bool, rollback: () -> Bool = { false },
        press: (Node) -> Bool, cancel: (Node) -> Void, menuTimeout: TimeInterval
    ) -> DeleteMenuAttemptCoordinator.AttemptOutcome {
        let cleanup = cancellationSnapshot ?? snapshot
        guard valid(), snapshot() == .empty else { return .failed("unsafe_baseline") }
        show()
        var state: Self? = .empty
        var loading: Node?
        wait(menuTimeout) {
            state = snapshot()
            if state == .empty && loading == nil { return false }
            if case let .loadingMenu(node) = state, loading == nil || loading == node {
                loading = node
                return false
            }
            return true
        }
        if state == .empty && loading == nil { return .menuNotFound(0) }
        guard case let .menu(menu, item) = state, loading == nil || loading == menu else {
            if case let .loadingMenu(node) = state, loading == node, cleanup() == state {
                cancel(node)
            }
            return .failed("unsafe_menu")
        }
        guard valid(), snapshot() == state, begin() else {
            if cleanup() == state { cancel(menu) }
            return .failed("delete_precondition")
        }
        guard valid(), snapshot() == state else {
            _ = rollback()
            if cleanup() == state { cancel(menu) }
            return .failed("delete_precondition")
        }
        // Even cannotComplete can have opened the sheet. Never issue another menu press.
        _ = press(item)
        loading = nil
        wait(2.5) {
            state = snapshot()
            if loading == nil && (state == .empty || state == .menu(menu, item)) { return false }
            if case let .loadingSheet(node) = state, loading == nil || loading == node {
                loading = node
                return false
            }
            return true
        }
        guard case let .sheet(sheet, confirm) = state, loading == nil || loading == sheet else { return .failed("unsafe_sheet") }
        guard valid(), snapshot() == state else {
            if cleanup() == state { cancel(sheet) }
            return .failed("confirm_precondition")
        }
        return press(confirm) ? .confirmClicked : .failed("confirm_result_unknown")
    }

    static func resolve(row: Node, window: Node, rows: [Node], menus: [Node], sheets: [Node],
                        actions: [Node], confirms: [Node], belongs: (Node, Node) -> Bool,
                        enabled: (Node) -> Bool, titleMatches: (Node) -> Bool) -> Self? {
        guard rows == [row], belongs(row, window) else { return nil }
        if menus.isEmpty && sheets.isEmpty { return .empty }
        if sheets.isEmpty, menus.count == 1, belongs(menus[0], row) {
            guard let action = actions.first else { return .loadingMenu(menus[0]) }
            guard actions.count == 1, belongs(action, menus[0]) else { return nil }
            return enabled(action) ? .menu(menus[0], action) : .loadingMenu(menus[0])
        }
        if menus.isEmpty, sheets.count == 1, belongs(sheets[0], window), titleMatches(sheets[0]) {
            guard let confirm = confirms.first else { return .loadingSheet(sheets[0]) }
            guard confirms.count == 1, belongs(confirm, sheets[0]) else { return nil }
            return enabled(confirm) ? .sheet(sheets[0], confirm) : .loadingSheet(sheets[0])
        }
        return nil
    }
}
