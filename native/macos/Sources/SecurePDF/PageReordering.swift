import Foundation

struct PageDragContext: Equatable {
    let token: UUID
    let documentID: UUID
    let revision: UInt64
    let ids: Set<UUID>
}
struct PageDropTarget: Equatable {
    let id: UUID
    let after: Bool
}
extension PageOrder {
    static func dropping(_ pages: [PageState], ids: Set<UUID>, target: PageDropTarget) throws -> [PageState] {
        guard !ids.isEmpty, ids.isSubset(of: Set(pages.map(\.id))), pages.contains(where: { $0.id == target.id }) else { throw DocumentError.invalidCommand }
        // Dropping on a member of the moving group is deliberately a no-op.
        guard !ids.contains(target.id) else { return pages }
        let moving = pages.filter { ids.contains($0.id) }
        var remaining = pages.filter { !ids.contains($0.id) }
        guard let index = remaining.firstIndex(where: { $0.id == target.id }) else { throw DocumentError.invalidCommand }
        remaining.insert(contentsOf: moving, at: index + (target.after ? 1 : 0))
        return remaining
    }
}

extension DocumentSession {
    func beginPageDrag(_ id: UUID) -> PageDragContext? {
        guard canAct(on: [id]), let documentID else { return nil }
        // Unsupported critical structures fail before a drag can start.
        do { try requireStructuralSupport() } catch { presentOperationError(error); return nil }
        let drag = PageDragContext(token: UUID(), documentID: documentID, revision: revision,
                                   ids: selectedPageIDs.contains(id) ? selectedPageIDs : [id])
        message = "Dragging \(drag.ids.count) \(drag.ids.count == 1 ? "page" : "pages"). Drop above or below a thumbnail; Escape cancels."
        pageDrag = drag
        return drag
    }
    func endPageDrag(_ token: UUID) {
        if let drag = pageDrag, drag.token == token {
            if revision == drag.revision { message = "Page order unchanged. Drop on another page to reorder." }
            pageDrag = nil
        }
    }
    func acceptPageDrop(_ payload: String, target: PageDropTarget) -> Bool {
        guard let drag = pageDrag, payload == drag.token.uuidString, !interactionBlocked else { return false }
        // Apply after mouse tracking finishes, avoiding reparenting the source
        // thumbnail while its native mouseDown method is on the stack.
        Task { @MainActor in
            do { try completePageDrag(drag, payload: payload, target: target) }
            catch { presentOperationError(error) }
        }
        return true
    }
    func completePageDrag(_ drag: PageDragContext, payload: String, target: PageDropTarget) throws {
        guard payload == drag.token.uuidString else { throw DocumentError.invalidCommand }
        try validateTargetRevision(documentID: drag.documentID, revision: drag.revision)
        guard canAct(on: drag.ids) else { throw DocumentError.invalidCommand }
        try recordEdit("Reorder Pages", after: PageOrder.dropping(pages, ids: drag.ids, target: target))
    }
}

