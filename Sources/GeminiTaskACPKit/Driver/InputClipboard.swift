import AppKit

/// Check both generation and exact bytes. NSPasteboard has no atomic compare-and-swap.
final class InputClipboard {
    typealias Snapshot = ImageExportSupport.PasteboardSnapshot
    struct Operations {
        let count: () -> Int
        let read: () -> Snapshot
        let clear: () -> Int
        let write: (Snapshot, Int) -> Bool

        static func live(_ board: NSPasteboard) -> Operations {
            Operations(count: { board.changeCount }, read: {
                ImageExportSupport.snapshotPasteboard(board)
            }, clear: { board.clearContents() }, write: { snapshot, generation in
                var objects: [NSPasteboardItem] = []
                for item in snapshot.items {
                    let object = NSPasteboardItem()
                    for (type, data) in item {
                        guard object.setData(data, forType: type) else { return false }
                    }
                    objects.append(object)
                }
                guard board.changeCount == generation else { return false }
                return board.writeObjects(objects)
            })
        }
    }

    private let operations: Operations
    private let original: Snapshot
    private var expected: Snapshot
    private var generation: Int
    private var dirty = false

    init?(_ operations: Operations) {
        let count = operations.count()
        let snapshot = operations.read()
        guard snapshot.isComplete, snapshot.items.allSatisfy({ !$0.isEmpty }),
              count == operations.count() else { return nil }
        self.operations = operations
        original = snapshot
        expected = snapshot
        generation = count
    }

    var generationMatches: Bool { operations.count() == generation }

    func ownsContents() -> Bool {
        operations.count() == generation && operations.read() == expected && operations.count() == generation
    }

    func stage(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let token = NSPasteboard.PasteboardType("org.gemini-task-acp.input-token")
        return replace(with: Snapshot(items: [[
            .fileURL: Data(url.standardizedFileURL.absoluteString.utf8),
            token: Data(UUID().uuidString.utf8)
        ]], isComplete: true))
    }

    private func replace(with next: Snapshot) -> Bool {
        guard ownsContents() else { return false }
        let cleared = operations.clear()
        guard cleared == generation &+ 1, operations.count() == cleared else { return false }
        generation = cleared
        expected = Snapshot(items: [], isComplete: true)
        dirty = true
        guard ownsContents() else { return false }
        if next.items.isEmpty { return true }
        guard operations.write(next, cleared) else { return false }
        let after = operations.count()
        guard after == cleared || after == cleared &+ 1 else { return false }
        expected = next
        generation = after
        return ownsContents()
    }

    func restore() -> Int? {
        guard dirty else { return nil }
        defer { dirty = false }
        guard replace(with: original) else { return nil }
        return generation
    }
}
