import Foundation

struct PageState: Identifiable, Equatable, Sendable {
    let id: UUID
    let sourceIndex: Int
    var rotation: Int
    var label: String? = nil
    var sourceID: UUID? = nil
    var contentID: UUID? = nil
    var effectiveSourceID: UUID? { contentID ?? sourceID }
    var drawings: [DrawingAnnotation] = []
    var originalCrop:PageRectangle? = nil
    var crop:PageRectangle? = nil
}

// Commands retain ordered value-state snapshots and stable IDs, never image buffers.
struct EditHistory {
    private(set) var commands: [PageEditCommand] = []
    private(set) var cursor = 0
    var canUndo: Bool { cursor > 0 }
    var canRedo: Bool { cursor < commands.count }
    mutating func record(_ command: PageEditCommand) {
        commands.removeSubrange(cursor...)
        commands.append(command)
        cursor += 1
    }
    mutating func undo() -> PageEditCommand? {
        guard canUndo else { return nil }
        cursor -= 1
        return commands[cursor]
    }
    mutating func redo() -> PageEditCommand? {
        guard canRedo else { return nil }
        defer { cursor += 1 }
        return commands[cursor]
    }
}

final class WorkCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws {
        lock.lock(); let value = cancelled; lock.unlock()
        if value { throw CancellationError() }
    }
}
