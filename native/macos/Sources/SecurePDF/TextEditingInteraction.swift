import AppKit
import PDFKit

// PDFKit bounds are only a pointer affordance. Every click must still pass
// the existing parser-backed ownership, font, geometry and revision checks.
@MainActor final class TextEditingController {
    weak var session: DocumentSession?
    let overlay = TextTargetOverlay(frame: .zero)
    private var monitor: Any?
    private var target: (PDFPage, PDFSelection)?
    private var consumedClick = false
    private var hoverRevision: UInt64?
    private var hoverDocument: UUID?
    private var pointerInWindow: CGPoint?
    init(session: DocumentSession) {
        self.session = session
        overlay.controller = self
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .leftMouseUp, .keyDown]) { [weak self] event in
            guard let self else { return event }; return self.event(event)
        }
    }
    deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
    func refreshOverlay() {
        guard let s = session, let host = s.pdfView.superview as? DrawingCanvasHost else { return }
        if hoverDocument != s.documentID || hoverRevision != s.revision {
            target = nil; hoverDocument = s.documentID; hoverRevision = s.revision
        }
        if overlay.superview !== host { host.addSubview(overlay) }
        overlay.frame = host.bounds
        overlay.isHidden = !s.existingTextClickMode || s.interactionBlocked
        if overlay.isHidden { clearHover() }
        host.window?.acceptsMouseMovedEvents = true
        overlay.needsDisplay = true
    }
    func clearHover() {
        target = nil; pointerInWindow = nil; overlay.needsDisplay = true
    }
    func updateHover(atWindowPoint point: CGPoint) {
        guard let s = session, s.existingTextClickMode, !s.interactionBlocked else { clearHover(); return }
        pointerInWindow = point
        target = candidate(at: s.pdfView.convert(point, from: nil))
        overlay.needsDisplay = true
    }
    func viewportChanged() {
        guard let point = pointerInWindow else { return }
        // With a stationary pointer, scrolling changes the candidate under it.
        updateHover(atWindowPoint: point)
    }
    var hoveredRect: CGRect? {
        guard let s = session, let (page, selection) = target,
              s.document?.index(for: page) != NSNotFound, !overlay.isHidden else { return nil }
        return overlay.convert(s.pdfView.convert(selection.bounds(for: page), from: page), from: s.pdfView).insetBy(dx: -3, dy: -2)
    }
    func candidate(at point: CGPoint) -> (PDFPage, PDFSelection)? {
        guard let s = session, s.pdfView.bounds.contains(point),
              let page = s.pdfView.page(for: point, nearest: false) else { return nil }
        let p = s.pdfView.convert(point, to: page)
        guard page.bounds(for: .cropBox).contains(p), page.annotation(at: p) == nil else { return nil }
        func valid(_ selection: PDFSelection?) -> PDFSelection? {
            guard let selection, let text = selection.string,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  selection.bounds(for: page).insetBy(dx: -3, dy: -2).contains(p) else { return nil }
            return selection
        }
        if let word = valid(page.selectionForWord(at: p)) { return (page, word) }
        // A click may land between glyphs or just off the baseline in a small
        // cell. Keep the fallback local and leave row ownership to the parser.
        for offset in [CGPoint.zero, CGPoint(x: -2, y: 0), CGPoint(x: 2, y: 0),
                       CGPoint(x: 0, y: -2), CGPoint(x: 0, y: 2)] {
            let probe = CGPoint(x: p.x + offset.x, y: p.y + offset.y)
            let index = page.characterIndex(at: probe)
            guard index != NSNotFound, index >= 0, index < page.numberOfCharacters else { continue }
            if let selection = valid(page.selection(for: NSRange(location: index, length: 1))) {
                return (page, selection)
            }
        }
        return nil
    }
    private func event(_ event: NSEvent) -> NSEvent? {
        guard let s = session, event.window === s.pdfView.window else { return event }
        if event.type == .leftMouseUp, consumedClick { consumedClick = false; return nil }
        guard s.existingTextClickMode, !s.interactionBlocked else { return event }
        let view = s.pdfView
        if event.type == .keyDown {
            let responder = view.window?.firstResponder as? NSView
            if event.keyCode == 53, responder === view || responder?.isDescendant(of: view) == true {
                s.stopExistingTextMode(); return nil
            }
            return event
        }
        let point = view.convert(event.locationInWindow, from: nil)
        refreshOverlay()
        updateHover(atWindowPoint: event.locationInWindow)
        if event.type == .leftMouseDown, view.bounds.contains(point), let page = view.page(for: point, nearest: false) {
            let location = view.convert(point, to: page)
            guard page.bounds(for: .cropBox).contains(location), page.annotation(at: location) == nil else { return event }
            consumedClick = true
            view.window?.makeFirstResponder(view)
            if let (_, selection) = target { view.setCurrentSelection(selection, animate: false) }
            else { view.clearSelection() }
            Task {
                do { try await s.prepareExistingText(at: location, on: page) }
                catch is CancellationError { s.message = "Text target check cancelled." }
                catch { s.presentTextEditingError(error) }
                self.refreshOverlay()
            }
            return nil
        }
        return event
    }
    func draw() {
        guard let rect = hoveredRect else { return }
        NSColor.controlAccentColor.withAlphaComponent(0.10).setFill()
        let path = NSBezierPath(roundedRect: rect, xRadius: 3, yRadius: 3)
        path.fill(); NSColor.controlAccentColor.setStroke(); path.lineWidth = 1.5
        path.setLineDash([4, 3], count: 2, phase: 0); path.stroke()
    }
}
@MainActor final class TextTargetOverlay: NSView {
    weak var controller: TextEditingController?
    private var hoverTracking: NSTrackingArea?
    override func updateTrackingAreas() {
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        hoverTracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        if let hoverTracking { addTrackingArea(hoverTracking) }
        super.updateTrackingAreas()
    }
    override func mouseExited(with event: NSEvent) { controller?.clearHover() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) { controller?.draw() }
}

@MainActor extension DocumentSession {
    func stopExistingTextMode() {
        if existingTextClickMode, message.hasPrefix("Edit Existing Text") {
            message = "Existing text editing ended."
        }
        existingTextClickMode = false
        textEditController?.refreshOverlay()
    }
    func inspectExistingTextClick(_ selection: PDFSelection) {
        guard existingTextClickMode, !interactionBlocked else { return }
        Task {
            do { try await prepareExistingText(selection) }
            catch is CancellationError { message = "Text target check cancelled." }
            catch { presentTextEditingError(error) }
            textEditController?.refreshOverlay()
        }
    }
}
