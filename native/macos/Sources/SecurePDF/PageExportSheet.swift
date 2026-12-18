import SwiftUI
import AppKit

struct PageExportSheet: View {
    @ObservedObject var session: DocumentSession
    @State private var format: PageExportFormat

    init(session: DocumentSession, initialFormat: PageExportFormat = .png) {
        self.session = session
        _format = State(initialValue: initialFormat)
    }
    @State private var pattern: PageExportPattern = .documentFirst
    @State private var dpi = 150
    @State private var quality = 90
    @State private var range = ""
    @State private var language = ""
    @State private var choosing = false
    @State private var token: WorkCancellation?
    @State private var progress = 0.0
    @State private var activity = ""
    @State private var report: PageExportReport?
    @State private var folder: URL?
    @State private var error: String?
    private var working: Bool { token != nil || choosing }
    private var stem: String { (session.name as NSString).deletingPathExtension }
    private var positions: [Int]? { try? PageRanges.parse(range, count: session.pages.count) }
    private var models: [String] { OCREngine.languages(resources: session.engineResources) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Export PDF Pages").font(.title2.bold())
                Spacer()
                Label("Offline", systemImage: "lock.shield").foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(session.name).font(.headline)
                    Picker("Format", selection: $format) {
                        ForEach(PageExportFormat.allCases) { Text($0.rawValue).tag($0) }
                    }
                    HStack {
                        TextField("Pages, e.g. 1-3,5", text: $range)
                            .textFieldStyle(.roundedBorder).accessibilityLabel("Pages to export")
                        Button("All") { range = "1-\(session.pages.count)" }
                        Button("Selected") { range = PageRanges.summary(session.selectedPositions) }
                            .disabled(session.selectedPositions.isEmpty)
                    }
                    if positions == nil {
                        Text("Enter a page range within 1–\(session.pages.count).").foregroundStyle(.red)
                    }
                    Picker("Filename pattern", selection: $pattern) {
                        ForEach(PageExportPattern.allCases) { Text($0.rawValue).tag($0) }
                    }
                    if let position = positions?.first {
                        Text("Example: \(pattern.filename(stem: stem, position: position, format: format))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if format == .text {
                        Picker("Image-only pages", selection: $language) {
                            Text("Export empty TXT if no selectable text").tag("")
                            if models.contains("eng") { Text("Recognize with English OCR").tag("eng") }
                            if models.contains("hin") { Text("Recognize with Hindi OCR").tag("hin") }
                            if models.count == 2 { Text("Recognize with English + Hindi OCR").tag("eng+hin") }
                        }
                        Text("Writes UTF-8 text in PDF extraction order. Columns and complex layouts may need review. OCR applies to pages without selectable text.")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Picker("Resolution", selection: $dpi) {
                            ForEach([72, 96, 150, 200, 300, 600], id: \.self) { Text("\($0) DPI").tag($0) }
                        }
                        if format == .jpeg {
                            Stepper("JPEG quality: \(quality)%", value: $quality, in: 10...100, step: 5)
                        }
                        Text("Exports the visible crop and rotation in sRGB on white. Large pages may need lower DPI.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("One file per page. Existing filenames stop export before writing. Completed files are kept if the job stops.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let report {
                        Divider()
                        Text(report.files.summary).font(.headline)
                        if !report.selectable.isEmpty { Text("PDF text layer: \(PageRanges.summary(report.selectable))") }
                        if !report.embeddedOCR.isEmpty { Text("Embedded SecurePDF OCR text: \(PageRanges.summary(report.embeddedOCR))") }
                        if report.containsSecurePDFOCR && report.embeddedOCR.isEmpty && format == .text { Text("This PDF contains a SecurePDF OCR layer. Some selectable text may be OCR-derived.").font(.caption) }
                        if !report.ocr.isEmpty { Text("Recognized by OCR during export: \(PageRanges.summary(report.ocr))") }
                        if !report.empty.isEmpty { Text("Empty TXT files (no text found): \(PageRanges.summary(report.empty))") }
                        if !report.files.completed.isEmpty { Text("Created: " + report.files.completed.joined(separator: ", ")).textSelection(.enabled) }
                        if !report.files.pending.isEmpty { Text("Pending: " + report.files.pending.joined(separator: ", ")).textSelection(.enabled) }
                        if let folder { Text(folder.path).font(.caption).textSelection(.enabled) }
                    }
                    if let error { Text(error).foregroundStyle(.red) }
                }.frame(maxWidth: .infinity, alignment: .leading).disabled(working)
            }
            if token != nil { ProgressView(activity, value: progress) }
            Divider()
            HStack {
                if let folder, let report, !report.files.completed.isEmpty {
                    Button("Show Output Folder") { NSWorkspace.shared.open(folder) }.disabled(working)
                }
                Spacer()
                Button(token == nil ? "Done" : "Cancel Job") {
                    if let token { token.cancel(); activity = "Cancelling…" }
                    else { session.pageExportPresented = false }
                }.keyboardShortcut(.cancelAction).disabled(choosing)
                Button("Choose Output Folder…") { Task { await run() } }
                    .keyboardShortcut(.defaultAction).disabled(working || positions == nil)
            }
        }.padding(22).frame(width: 650, height: 550)
            .interactiveDismissDisabled(working)
            .onAppear {
                range = session.selectedPositions.isEmpty ? "1-\(session.pages.count)" : PageRanges.summary(session.selectedPositions)
            }
            .onDisappear { token?.cancel() }
    }

    @MainActor private func run() async {
        guard !working, let positions, !positions.isEmpty else { return }
        error = nil
        do {
            let request = try session.workingExportRequest()
            let options = PageExportOptions(format: format, dpi: dpi, quality: quality, pattern: pattern,
                                            ocrLanguage: format == .text && !language.isEmpty ? language : nil)
            let name = stem
            choosing = true
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.canCreateDirectories = true
            panel.prompt = "Export Here"
            let output: URL? = await withCheckedContinuation { continuation in
                panel.begin { continuation.resume(returning: $0 == .OK ? panel.url : nil) }
            }
            choosing = false
            guard let output else { return }
            folder = output
            report = nil
            let cancellation = WorkCancellation()
            token = cancellation
            progress = 0
            activity = "Preparing export…"
            let access = output.startAccessingSecurityScopedResource()
            defer { if access { output.stopAccessingSecurityScopedResource() }; token = nil }
            report = await Task.detached {
                PDFPageExport.run(request, positions: positions, stem: name, folder: output, options: options,
                                  cancellation: cancellation) { value, message in
                    Task { @MainActor in
                        if token === cancellation { progress = value; activity = message }
                    }
                }
            }.value
        } catch { self.error = error.localizedDescription }
    }
}
