import SwiftUI
import AppKit
import UniformTypeIdentifiers

private struct PPTXReport: Decodable {
    let slides: Int
    let textPages: Int
    let hindiReview: Bool
    let mixedSizes: Bool
}

private enum PPTXExport {
    static func save(_ request: ExportRequest, mode: String, destination: URL, provider: URL,
                     cancellation: WorkCancellation, progress: @escaping @Sendable (Double, String) -> Void) throws -> String {
        guard !request.requiresProtectedOutput else { throw PDFSecurityError.protectionRequired }
        guard (1...50).contains(request.pages.count) else {
            throw DocumentError.preservation("Export up to 50 pages per PowerPoint job.")
        }
        let workspace = try OCRWorkspace(shortName: true)
        let root = workspace.root
        try ExportCoordinator.export(request, to: root.appendingPathComponent("input.pdf"), cancellation: cancellation) {
            progress($0 * 0.15, "Preparing PDF…")
        }
        try Data(mode.utf8).write(to: root.appendingPathComponent("pptx-mode.txt"))
        let resources = request.engineResources ?? Bundle.main.resourceURL!
        let cancellationMonitor = DispatchSource.makeTimerSource(queue: .global())
        let job = EngineJob()
        cancellationMonitor.schedule(deadline: .now(), repeating: .milliseconds(30))
        cancellationMonitor.setEventHandler { if (try? cancellation.check()) == nil { job.cancel() } }
        cancellationMonitor.resume()
        defer { cancellationMonitor.cancel() }
        do {
            try cancellation.check()
            _ = try job.run(command: "pdf_pptx_prepare", root: root, resources: resources, timeout: 240) {
                progress(0.15 + $0 * 0.55, "Reconstructing slides…")
            }
            try cancellation.check()
            progress(0.75, "Saving and checking the PowerPoint file…")
            _ = try job.run(command: "office_pptx_create", root: root, resources: resources, timeout: 190,
                            officeProvider: provider, progress: { _ in })
        } catch EngineError.cancelled { throw CancellationError() }
        catch EngineError.failed(let code) {
            let messages = [
                "PPTX_NO_TEXT": "No editable text was found. Select Exact Visual for scanned pages.",
                "PPTX_ROTATED_EDITABLE": "Editable Reconstruction requires upright source pages. Use Exact Visual or correct page rotation first.",
                "PPTX_TRANSFORMED_TEXT": "Angled or vertical text was detected. Choose Exact Visual to retain its appearance."
            ]
            throw DocumentError.preservation(messages[code] ?? "PowerPoint export could not complete (\(code)). Try fewer pages or use Exact Visual.")
        }
        let report = try JSONDecoder().decode(PPTXReport.self, from: Data(contentsOf: root.appendingPathComponent("pptx-report.json")))
        let protections = try ([request.snapshot] + request.sources.values.map(\.snapshot)).map { try ProtectedSource(url: $0) }
            + request.protectedInputs + request.sources.values.compactMap(\.original)
        try AtomicOutput.write(to: destination, source: request.source, protectedCopies: protections, cancellation: cancellation) { stage in
            try ExportCoordinator.copyBytes(from: root.appendingPathComponent("out/input.pptx"), to: stage,
                                            cancellation: cancellation, progress: { _ in })
        }
        var notes = ["Saved \(report.slides) slides."]
        if mode == "editable" { notes.append("Editable text on \(report.textPages) slides. Other artwork is a page image.") }
        if report.mixedSizes { notes.append("Mixed page sizes were fitted to the first page’s slide size.") }
        if report.hindiReview { notes.append("Compare Hindi spelling and spacing against the PDF.") }
        return notes.joined(separator: " ")
    }
}

struct PPTXExportSheet: View {
    @ObservedObject var session: DocumentSession
    @State private var mode = "visual"
    @State private var token: WorkCancellation?
    @State private var choosing = false
    @State private var progress = 0.0
    @State private var activity = ""
    @State private var result: String?
    @State private var error: String?

    private var busy: Bool { choosing || token != nil }
    private var provider: URL? {
        OfficePDF.candidates(resources: session.engineResources).first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
    private var artifexAvailable: Bool { PDFToXLSX.available(resources: session.engineResources) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Export PDF to PowerPoint").font(.title2.bold())
                Spacer()
                Label("Offline", systemImage: "lock.shield").foregroundStyle(.secondary)
            }
            Text(session.name).font(.headline)
            Picker("Mode", selection: $mode) {
                Text("Exact Visual").tag("visual")
                Text("Editable Reconstruction").tag("editable")
            }.disabled(busy)
            Text(mode == "visual"
                 ? "Places each PDF page on a slide as a high-resolution image."
                 : "Rebuilds horizontal text as editable PowerPoint text boxes using Artifex geometry. Images and graphics are retained as a slide background. Review font substitutions, spacing and Hindi OCR.")
            Text("LibreOffice Impress saves the PPTX. The first PDF page sets the slide size. Pages of other sizes are fitted proportionally. Up to 50 pages.")
                .font(.caption).foregroundStyle(.secondary)
            if !artifexAvailable || provider == nil {
                Text("This export needs the configured Artifex runtime and LibreOffice. Restore the complete app or install the local providers.").foregroundStyle(.red)
            }
            if let error { Text(error).foregroundStyle(.red) }
            if let result { Text(result).textSelection(.enabled) }
            if token != nil { ProgressView(activity, value: progress) }
            HStack {
                Spacer()
                Button(token == nil ? "Done" : "Cancel Job") {
                    if let token { token.cancel() }
                    else { session.pptxExportPresented = false }
                }.keyboardShortcut(.cancelAction).disabled(choosing)
                Button("Save PPTX…") { Task { await save() } }
                    .keyboardShortcut(.defaultAction).disabled(busy || !artifexAvailable || provider == nil)
            }
        }.padding(22).frame(width: 560).interactiveDismissDisabled(busy)
            .onDisappear { token?.cancel() }
    }

    @MainActor private func save() async {
        guard !busy, let window = NSApp.keyWindow, let provider, let type = UTType(filenameExtension: "pptx") else { return }
        error = nil
        result = nil
        do {
            let request = try session.workingExportRequest()
            let mode = mode
            choosing = true
            let stem = (session.name as NSString).deletingPathExtension
            let destination = await ExportCoordinator.chooseDestination(name: stem + "-" + mode + ".pptx", type: type, window: window)
            choosing = false
            guard let destination else { return }
            let cancellation = WorkCancellation()
            token = cancellation
            progress = 0
            activity = "Preparing export…"
            let scoped = destination.startAccessingSecurityScopedResource()
            defer { if scoped { destination.stopAccessingSecurityScopedResource() }; token = nil }
            result = try await Task.detached {
                try PPTXExport.save(request, mode: mode, destination: destination, provider: provider, cancellation: cancellation) { value, status in
                    Task { @MainActor in
                        if token === cancellation { progress = value; activity = status }
                    }
                }
            }.value
        } catch is CancellationError { result = "Export cancelled." }
        catch { self.error = error.localizedDescription }
    }
}
