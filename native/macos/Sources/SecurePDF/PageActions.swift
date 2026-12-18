import AppKit

extension DocumentSession {
    // Explicit stable-ID targets never borrow or overwrite the sidebar selection.
    func canAct(on ids: Set<UUID>) -> Bool {
        !editingBlocked && document != nil && !ids.isEmpty && ids.isSubset(of: Set(pages.map(\.id)))
    }
    func validateTargetRevision(documentID expectedID: UUID?, revision expectedRevision: UInt64) throws {
        guard documentID == expectedID, revision == expectedRevision else {
            throw DocumentError.preservation("The document changed while the dialog was open. No pages were changed. Please try again.")
        }
    }
    func deletePages(_ ids: Set<UUID>) throws {
        guard canAct(on: ids) else { throw DocumentError.invalidCommand }
        guard ids.count < pages.count else {
            throw DocumentError.preservation("Keep at least one page in the document. Clear the selection and choose fewer pages to delete.")
        }
        try recordEdit("Delete Pages", after: pages.filter { !ids.contains($0.id) })
    }
    func requestDeletePages(_ ids: Set<UUID>) {
        guard canAct(on: ids), let window = documentWindow ?? NSApp.keyWindow else { return }
        do {
            try requireStructuralSupport()
            guard ids.count < pages.count else { throw DocumentError.preservation("Keep at least one page. Choose fewer pages to delete.") }
        } catch { presentOperationError(error); return }
        let expectedID = documentID, expectedRevision = revision
        let positions = pages.enumerated().compactMap { ids.contains($0.element.id) ? $0.offset + 1 : nil }
        Task {
            guard !editingBlocked else { return }
            presentingPageConfirmation = true
            defer { presentingPageConfirmation = false }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "Delete \(ids.count == 1 ? "1 page" : "\(ids.count) pages")?"
            alert.informativeText = "Pages \(PageRanges.summary(positions)) will be removed from this working document. \(pages.count - ids.count) pages will remain. Undo restores them; the original PDF is preserved."
            alert.addButton(withTitle: "Delete Pages"); alert.addButton(withTitle: "Cancel")
            alert.buttons[0].hasDestructiveAction = true
            // Return defaults to Cancel, avoiding accidental destructive activation.
            alert.buttons[0].keyEquivalent = ""; alert.buttons[1].keyEquivalent = "\r"
            let confirmed = await withCheckedContinuation { c in
                alert.beginSheetModal(for: window) { c.resume(returning: $0 == .alertFirstButtonReturn) }
            }
            guard confirmed else { return }
            presentingPageConfirmation = false
            do {
                try validateTargetRevision(documentID: expectedID, revision: expectedRevision)
                try deletePages(ids)
            } catch { presentOperationError(error) }
        }
    }
}
