import AppKit
import PDFKit
import SwiftUI

struct RedactionRegion: Identifiable, Codable, Sendable {
    var id = UUID()
    let page: Int
    let rect: [Double] // PDF coordinates, including crop origin
    var bounds: CGRect { CGRect(x: rect[0], y: rect[1], width: rect[2] - rect[0], height: rect[3] - rect[1]) }
    enum CodingKeys: String, CodingKey { case page, rect }
}

enum PermanentRedaction {
    static func available(resources: URL?) -> Bool {
        let folder = resources ?? Bundle.main.resourceURL
        guard let folder, let data = try? Data(contentsOf: folder.appendingPathComponent("DevelopmentRuntime.json")),
              let config = try? JSONDecoder().decode([String: String].self, from: data),
              let configured = config["artifexPython"] ?? config["pdf2docxTrialPython"] else { return false }
        let path = configured.hasPrefix("/") ? configured : folder.deletingLastPathComponent().appendingPathComponent(configured).path
        return FileManager.default.isExecutableFile(atPath: path)
    }

    static func apply(root: URL, regions: [RedactionRegion], request: ExportRequest, destination: URL,
                      cancellation: WorkCancellation, progress: @escaping @Sendable (Double) -> Void) throws {
        struct Plan: Encodable { let version = 1; let regions: [RedactionRegion] }
        try cancellation.check()
        try JSONEncoder().encode(Plan(regions: regions)).write(to: root.appendingPathComponent("redaction.json"))
        let job = EngineJob()
        let monitor = DispatchSource.makeTimerSource(queue: .global())
        monitor.schedule(deadline: .now(), repeating: .milliseconds(40))
        monitor.setEventHandler { if (try? cancellation.check()) == nil { job.cancel() } }
        monitor.resume()
        defer { monitor.cancel() }
        do {
            _ = try job.run(command: "pdf_redact", root: root.resolvingSymlinksInPath(),
                            resources: request.engineResources ?? Bundle.main.resourceURL!, timeout: 120, progress: progress)
        } catch EngineError.cancelled { throw CancellationError() }
        catch EngineError.failed(let code) {
            let message: String
            switch code {
            case "REDACTION_ANNOTATIONS": message = "This PDF contains annotations or forms. Redaction requires a copy with these removed."
            case "REDACTION_SIGNATURE": message = "This PDF contains digital signatures. Use an unsigned copy for redaction."
            case "REDACTION_LAYERS": message = "This PDF contains optional layers. Redaction of layered documents has not been qualified."
            case "REDACTION_PROTECTED": message = "Use an unlocked, unprotected PDF for redaction."
            case "REDACTION_TEXT_VERIFY": message = "Some marked text could still be extracted. No destination was replaced. Enclose the complete word or line and review the mark again."
            case "REDACTION_VERIFY": message = "The exported PDF did not retain the required page geometry or cleanup state. No destination was replaced."
            default: message = "Redaction verification failed (\(code)). Choose a smaller region or another PDF."
            }
            throw DocumentError.preservation(message)
        }
        let output = root.appendingPathComponent("output.pdf")
        guard let reopened = PDFDocument(url: output), reopened.pageCount == request.pages.count else { throw DocumentError.invalidPDF }
        let protection = try ProtectedSource(url: request.snapshot)
        let imports = request.sources.values.compactMap(\.original)
        try AtomicOutput.write(to: destination, source: request.source,
                               protectedCopies: [protection] + request.protectedInputs + imports, cancellation: cancellation) { stage in
            try ExportCoordinator.copyBytes(from: output, to: stage, cancellation: cancellation, progress: { _ in })
            guard let checked = PDFDocument(url: stage), checked.pageCount == reopened.pageCount else { throw DocumentError.invalidPDF }
        }
    }
}

final class RedactionPDFView: PDFView {
    var onMark: ((Int, CGRect) -> Void)?
    var marking = true
    private var start: CGPoint?
    private var target: PDFPage?
    private var rubberBand: PDFAnnotation?
    override func mouseDown(with event: NSEvent) {
        guard marking else { super.mouseDown(with: event); return }
        let local = convert(event.locationInWindow, from: nil)
        guard let page = page(for: local, nearest: false) else { return }
        target = page
        start = convert(local, to: page)
    }
    override func mouseDragged(with event: NSEvent) {
        guard marking, let start, let page = target else { return }
        let end = convert(convert(event.locationInWindow, from: nil), to: page)
        let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y))
            .intersection(page.bounds(for: .cropBox))
        guard !rect.isNull else { return }
        if let rubberBand { page.removeAnnotation(rubberBand) }
        let annotation = PDFAnnotation(bounds: rect, forType: .square, withProperties: nil)
        annotation.color = .systemRed
        annotation.interiorColor = .systemRed.withAlphaComponent(0.15)
        page.addAnnotation(annotation)
        rubberBand = annotation
    }
    override func mouseUp(with event: NSEvent) {
        guard marking, let start, let page = target, let document else { super.mouseUp(with: event); return }
        defer {
            if let rubberBand { page.removeAnnotation(rubberBand) }
            rubberBand = nil
            self.start = nil
            target = nil
        }
        let end = convert(convert(event.locationInWindow, from: nil), to: page)
        let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y)).intersection(page.bounds(for: .cropBox))
        if rect.width >= 2 && rect.height >= 2 { onMark?(document.index(for: page), rect) }
    }
}

struct RedactionCanvas: NSViewRepresentable {
    let document: PDFDocument
    let marks: [RedactionRegion]
    let marking: Bool
    let onMark: (Int, CGRect) -> Void
    func makeNSView(context: Context) -> RedactionPDFView {
        let view = RedactionPDFView()
        view.document = document
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.setAccessibilityLabel("Redaction preview. Drag to mark an area on a page.")
        return view
    }
    func updateNSView(_ view: RedactionPDFView, context: Context) {
        if view.document !== document { view.document = document }
        view.marking = marking
        view.onMark = onMark
        for index in 0..<document.pageCount {
            guard let page = document.page(at: index) else { continue }
            for annotation in page.annotations where annotation.userName == "SecurePDFRedactionPreview" {
                page.removeAnnotation(annotation)
            }
            for mark in marks where mark.page == index {
                let annotation = PDFAnnotation(bounds: mark.bounds, forType: .square, withProperties: nil)
                annotation.userName = "SecurePDFRedactionPreview"
                annotation.color = .systemRed
                annotation.interiorColor = .systemRed.withAlphaComponent(0.22)
                page.addAnnotation(annotation)
            }
        }
    }
}

struct RedactionSheet: View {
    @ObservedObject var session: DocumentSession
    @State private var root: URL?
    @State private var request: ExportRequest?
    @State private var preview: PDFDocument?
    @State private var marks: [RedactionRegion] = []
    @State private var reviewing = false
    @State private var confirm = false
    @State private var token: WorkCancellation?
    @State private var progress = 0.0
    @State private var error: String?
    @State private var saved: URL?
    @State private var appliedCount = 0
    private var working: Bool { token != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(saved == nil ? "Permanent Redaction" : "Redacted Copy Saved").font(.title2.bold())
            Text(saved == nil ? (reviewing ? "2 · Review every marked region before Apply." : "1 · Drag over text or images to mark them. Marks are previews until Apply.") : "Reopen the exported copy and review each redacted page before sharing.")
                .font(.callout)
            if let preview {
                RedactionCanvas(document: preview, marks: marks, marking: !reviewing && !working && saved == nil) { page, rect in
                    if marks.count < 200 { marks.append(RedactionRegion(page: page, rect: [rect.minX, rect.minY, rect.maxX, rect.maxY])) }
                }.frame(minHeight: 340)
            } else { ProgressView("Preparing private review copy…").frame(maxWidth: .infinity, minHeight: 340) }
            HStack {
                Text(saved == nil ? "\(marks.count) marked regions" : "\(appliedCount) applied regions").font(.caption)
                Spacer()
                if saved == nil {
                    Button("Remove Last Mark") { _ = marks.popLast() }.disabled(reviewing || marks.isEmpty || working)
                    Button("Clear Marks") { marks = [] }.disabled(reviewing || marks.isEmpty || working)
                }
            }
            Text("The exported copy removes marked text, image pixels and intersecting vector paths. It also removes bookmarks, metadata, attachments and links. Annotation/form, signed and layered PDFs require a separate supported copy. Vector paths touching a mark may be removed beyond its boundary.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Alternate text and accessibility tags are removed throughout the copy. Complex-script search or copy order may change outside marked areas.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if working { ProgressView(value: progress) }
            HStack {
                Button(working ? "Cancel Job" : "Done") {
                    if let token { token.cancel() } else { session.redactionPresented = false }
                }.keyboardShortcut(.cancelAction)
                Spacer()
                if let saved {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                } else {
                    if reviewing { Button("Back to Mark") { reviewing = false } }
                    Button(reviewing ? "Apply and Export…" : "Review Marks") {
                        if reviewing { confirm = true } else { reviewing = true }
                    }.disabled(working || marks.isEmpty || preview == nil)
                }
            }
        }.padding(20).frame(minWidth: 680, idealWidth: 780, minHeight: 620)
            .interactiveDismissDisabled(working)
            .task { await prepare() }
            .onDisappear { token?.cancel(); if let root { try? FileManager.default.removeItem(at: root) } }
            .alert("Permanently remove marked content?", isPresented: $confirm) {
                Button("Apply and Export", role: .destructive) { Task { await apply() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The exported PDF cannot recover the removed content. Review all \(marks.count) regions. A separate file will be created. Keep your original securely.")
            }
    }

    @MainActor private func prepare() async {
        let cancellation = WorkCancellation()
        token = cancellation
        defer { token = nil }
        do {
            let snapshot = try session.workingExportRequest()
            guard !snapshot.requiresProtectedOutput else { throw PDFSecurityError.protectionRequired }
            request = snapshot
            let directory = try SecureFileAccess.workspace()
            root = directory
            let document = try await Task.detached {
                try ExportCoordinator.export(snapshot, to: directory.appendingPathComponent("input.pdf"),
                                             cancellation: cancellation, progress: { _ in })
                guard let pdf = PDFDocument(url: directory.appendingPathComponent("input.pdf")) else { throw DocumentError.invalidPDF }
                return pdf
            }.value
            try cancellation.check()
            preview = document
            if let selection = session.pdfView.currentSelection, let original = session.document {
                for line in selection.selectionsByLine() {
                    for page in line.pages {
                        let rect = line.bounds(for: page)
                        if !rect.isEmpty {
                            marks.append(RedactionRegion(page: original.index(for: page), rect: [rect.minX, rect.minY, rect.maxX, rect.maxY]))
                        }
                    }
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func apply() async {
        guard let root, let request, let window = session.documentWindow?.attachedSheet ?? NSApp.keyWindow else { return }
        let cancellation = WorkCancellation()
        token = cancellation
        error = nil
        defer { token = nil }
        guard let destination = await ExportCoordinator.chooseDestination(
            name: (session.name as NSString).deletingPathExtension + "-redacted.pdf", type: .pdf, window: window) else { return }
        let regions = marks
        do {
            let redacted = try await Task.detached {
                let candidate = root.appendingPathComponent("output.pdf")
                if FileManager.default.fileExists(atPath: candidate.path) { try FileManager.default.removeItem(at: candidate) }
                try PermanentRedaction.apply(root: root, regions: regions, request: request, destination: destination,
                                             cancellation: cancellation) { value in
                    Task { @MainActor in progress = value }
                }
                return PDFDocument(url: destination)
            }.value
            preview = redacted
            appliedCount = marks.count
            marks = []
            saved = destination
            session.redactionPresented=false
            session.reviewPDFOutput(destination,kind:.redacted)
        } catch is CancellationError { error = "Redaction cancelled before saving. Review your marks and try again." }
        catch { self.error = error.localizedDescription }
    }
}
