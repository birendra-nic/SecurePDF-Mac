import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct DOCXExportSheet: View {
    @ObservedObject var session: DocumentSession
    var exportingRTF = false
    @State private var mode: DOCXMode = .visual
    @State private var choosing = false
    @State private var token: WorkCancellation?
    @State private var progress = 0.0
    @State private var activity = ""
    @State private var message: String?
    @State private var error: String?
    @State private var output: URL?

    private var modes: [DOCXMode] {
        let resources = session.engineResources ?? Bundle.main.resourceURL!
        let configURL = resources.appendingPathComponent("DevelopmentRuntime.json")
        let config = (try? Data(contentsOf: configURL)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
        var modes: [DOCXMode] = []
        let contents = resources.deletingLastPathComponent()
        if let configured = config?["artifexPython"] ?? config?["pdf2docxTrialPython"],
           FileManager.default.isExecutableFile(atPath: configured.hasPrefix("/") ? configured : contents.appendingPathComponent(configured).path) {
            modes.append(.artifex)
            if OfficePDF.candidates(resources: resources).contains(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) {
                modes.append(.artifexOffice)
            }
        }
        return modes + [.visual]
    }

    private var busy: Bool { choosing || token != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(exportingRTF ? "Export PDF to RTF" : "Export PDF to Word").font(.title2.bold())
                Spacer()
                Label("Offline", systemImage: "lock.shield").foregroundStyle(.secondary)
            }
            Text(session.name).font(.headline)
            if exportingRTF {
                Text("Creates an editable Rich Text document with Artifex and LibreOffice. Review fonts, tables and page breaks against the PDF. For scans, run OCR first.")
                if !modes.contains(.artifexOffice) {
                    Text("Artifex and LibreOffice are required. Restore the complete app bundle or configure the local providers.").foregroundStyle(.red)
                }
            } else {
                Picker("Mode", selection: $mode) {
                    ForEach(modes) { Text($0.title).tag($0) }
                }.disabled(busy)
            }
            if !exportingRTF && mode == .visual {
                Text("One image per PDF page, including visible annotations. Preserves the visible layout at up to 150 DPI with a small Word margin. Page contents are images.")
            } else if mode == .artifexOffice {
                Text("Artifex creates an editable DOCX, then LibreOffice saves a new DOCX. This can change spacing, fonts and page breaks. Compare it with Artifex alone.")
            } else if mode == .artifex {
                Text("Offline converter for PDFs with selectable text. Compare page breaks, fonts, tables and graphics with the original. For scanned PDFs, run OCR / Searchable PDF before exporting.")
            }
            if let message {
                ScrollView {
                    Text(message).font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 140)
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if token != nil { ProgressView(activity, value: progress) }
            Divider()
            HStack {
                if let output { Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([output]) } }
                Spacer()
                Button(token == nil ? "Done" : "Cancel Job") {
                    if let token { token.cancel(); activity = "Cancelling…" }
                    else if exportingRTF { session.rtfExportPresented = false }
                    else { session.docxExportPresented = false }
                }.keyboardShortcut(.cancelAction).disabled(choosing)
                Button(exportingRTF ? "Save RTF…" : "Save DOCX…") { Task { await run() } }
                    .keyboardShortcut(.defaultAction).disabled(busy || (exportingRTF && !modes.contains(.artifexOffice)))
            }
        }.padding(22).frame(width: 555)
            .interactiveDismissDisabled(busy)
            .onChange(of: mode) { _ in clearResult() }
            .onAppear { mode = exportingRTF ? .rtf : (modes.first ?? .visual) }
            .onDisappear { token?.cancel() }
    }

    private func clearResult() {
        message = nil
        error = nil
        output = nil
    }

    @MainActor private func run() async {
        guard !busy, let window = NSApp.keyWindow, let type = exportingRTF ? UTType.rtf : UTType(filenameExtension: "docx") else { return }
        clearResult()
        do {
            let request = try session.workingExportRequest()
            let mode: DOCXMode = exportingRTF ? .rtf : mode
            let stem = (session.name as NSString).deletingPathExtension
            choosing = true
            let destination = await ExportCoordinator.chooseDestination(name: exportingRTF ? stem + ".rtf" : stem + "-" + mode.rawValue + ".docx", type: type, window: window)
            choosing = false
            guard let destination else { return }
            let cancellation = WorkCancellation()
            token = cancellation
            progress = 0
            activity = "Preparing conversion…"
            let scoped = destination.startAccessingSecurityScopedResource()
            defer { if scoped { destination.stopAccessingSecurityScopedResource() }; token = nil }
            let report = try await Task.detached {
                try PDFToDOCX.convert(request, mode: mode, language: nil, to: destination, cancellation: cancellation) { value, status in
                    Task { @MainActor in
                        if token === cancellation { progress = value; activity = status }
                    }
                }
            }.value
            output = destination
            var details = [mode == .visual ? "Saved as page images. Text, tables and images are part of the page pictures." :
                            "Saved editable text. Layout and pagination can change. Check reading order and table cells. Text inside images on pages with selectable text may be missing."]
            if mode == .rtf {
                details = ["Saved editable RTF and verified its text against the intermediate Word document. Review fonts, pagination and tables against the PDF."]
            }
            if mode == .layout {
                details = ["Saved an editable layout. Compare the document with the PDF, especially QR codes, images, fonts and table boundaries."]
                let warnings = Set(report.layoutWarnings)
                if warnings.contains("DOCX_FONT_SUBSTITUTED") || warnings.contains("DOCX_FONT_NOT_EMBEDDED") {
                    details.append("Some fonts were substituted or depend on fonts installed on the computer opening the DOCX.")
                }
                if warnings.contains("DOCX_VECTOR_RASTERIZED") {
                    details.append("Some drawings were converted into images.")
                }
                if warnings.contains("DOCX_HYPERLINK_UNMAPPED") {
                    details.append("Some PDF links could not be reconstructed.")
                }
            }
            if mode == .artifexOffice {
                details = ["Saved through Artifex and LibreOffice. Compare page breaks, fonts, tables and graphics with the PDF and Artifex-only output."]
                if report.officeChangedCharacters > 0 {
                    details.append("Review required: LibreOffice removed or changed \(report.officeChangedCharacters) text characters compared with Artifex. Use Artifex alone if content is missing.")
                }
            }
            if mode == .artifex {
                details = ["Saved editable text with Artifex pdf2docx. Review pagination, table cells and graphics against the PDF."]
            }
            if !report.missingText.isEmpty { details.append("No text recovered on pages \(PageRanges.summary(report.missingText)).") }
            if !report.ocrPages.isEmpty { details.append("OCR attempted on pages \(PageRanges.summary(report.ocrPages)). \(report.lowConfidenceWords) words were flagged as low confidence.") }
            if report.containsPriorOCR && mode == .editable { details.append("The source already contained SecurePDF OCR text. Review it for recognition errors.") }
            message = details.joined(separator: "\n")
        } catch is CancellationError { message = "Conversion cancelled. The destination was left intact." }
        catch { self.error = error.localizedDescription }
    }
}
