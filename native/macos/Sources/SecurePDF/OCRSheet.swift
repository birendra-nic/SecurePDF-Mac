import SwiftUI
import AppKit

struct OCRSheet: View {
    @ObservedObject var session: DocumentSession
    @State private var selectedOnly: Bool
    @State private var language: String
    @State private var result: OCRResult?
    @State private var request: ExportRequest?
    @State private var token: WorkCancellation?
    @State private var progress = 0.0
    @State private var activity = ""
    @State private var error: String?
    @State private var choosing = false

    init(session: DocumentSession) {
        self.session = session
        _selectedOnly = State(initialValue: !session.selectedPageIDs.isEmpty)
        let models = OCREngine.languages(resources: session.engineResources)
        _language = State(initialValue: models.contains("eng") && models.contains("hin") ? "eng+hin" : models.first ?? "")
    }

    private var working: Bool { token != nil || choosing }
    private var models: [String] { OCREngine.languages(resources: session.engineResources) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("OCR · Searchable PDF").font(.title2.bold())
                Spacer()
                Label("Offline", systemImage: "lock.shield")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(session.name).font(.headline).lineLimit(2)
                    Text("Tesseract · Bundled local language models").font(.caption).foregroundStyle(.secondary)
                    if let result {
                        Text("\(result.pages) pages processed · \(result.skipped) pages with existing text skipped").font(.headline)
                        Text("\(result.words) recognized words · Mean confidence \(result.confidence, specifier: "%.1f") / 100 · \(result.reports.reduce(0) { $0 + $1.lowConfidenceWords }) below 60")
                        Text("Confidence is an engine estimate. Spelling, Hindi matras, reading order and low-quality scans need review.")
                            .font(.callout).foregroundStyle(.secondary)
                        if result.words == 0 {
                            Text("No text was recognized. Check the language, scan clarity and orientation before saving.").foregroundStyle(.orange)
                        } else {
                            Text(result.text.prefix(40000)).font(.body).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            Button("Copy Recognized Text") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(result.text, forType: .string)
                            }.help("Copy all recognized text to the local clipboard")
                        }
                    } else {
                        Picker("Pages", selection: $selectedOnly) {
                            Text("Selected pages (\(session.selectedPositions.count))").tag(true).disabled(session.selectedPositions.isEmpty)
                            Text("All pages (\(session.pages.count))").tag(false)
                        }
                        Picker("Language", selection: $language) {
                            if models.contains("eng") { Text("English").tag("eng") }
                            if models.contains("hin") { Text("हिन्दी / Hindi").tag("hin") }
                            if models.count == 2 { Text("English + हिन्दी").tag("eng+hin") }
                        }.accessibilityLabel("OCR language")
                        if models.isEmpty {
                            Text("Offline OCR models are unavailable. Rebuild the app with the OCR runtime and English/Hindi models.").foregroundStyle(.red)
                        }
                        Text("Adds invisible selectable text over the original page content. Existing text pages are skipped. Recognition is limited to the visible crop area and a 4,000-pixel rendering edge.")
                            .font(.callout)
                        Text("Output is saved as a separate searchable PDF. Review recognized text before using it for important work. Changes invalidate existing digital signatures.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                }.frame(maxWidth: .infinity, alignment: .leading).disabled(working)
            }
            VStack {
                if token != nil { ProgressView(activity, value: progress) }
            }.frame(height: 38)
            Divider()
            HStack {
                Spacer()
                Button(token == nil ? "Done" : "Cancel Job") {
                    if let token { token.cancel(); activity = "Cancelling…" }
                    else { session.ocrPresented = false }
                }.keyboardShortcut(.cancelAction).disabled(choosing)
                if result != nil {
                    Button("Recognize Again") { result = nil; request = nil; error = nil }.disabled(working)
                    Button("Save Searchable PDF…") { Task { await save() } }.disabled(working || result?.words == 0)
                } else {
                    Button("Run OCR") { Task { await run() } }
                        .keyboardShortcut(.defaultAction).disabled(working || language.isEmpty || models.isEmpty)
                }
            }.fixedSize(horizontal: false, vertical: true)
        }.padding(22).frame(width: 690, height: 610)
            .interactiveDismissDisabled(working)
            .onDisappear { token?.cancel() }
    }

    @MainActor private func run() async {
        guard !working else { return }
        error = nil
        let cancellation = WorkCancellation()
        token = cancellation
        progress = 0
        activity = "Preparing OCR…"
        defer { token = nil }
        do {
            let snapshot = try session.workingExportRequest()
            let positions = selectedOnly ? session.selectedPositions : Array(1...session.pages.count)
            let chosen = language
            result = try await Task.detached {
                try OCREngine.recognize(snapshot, positions: positions, language: chosen, cancellation: cancellation) { value, message in
                    Task { @MainActor in
                        if token === cancellation { progress = value; activity = message }
                    }
                }
            }.value
            request = snapshot
        } catch is CancellationError { error = "OCR cancelled. You can choose fewer pages and run it again." }
        catch { self.error = error.localizedDescription }
    }

    @MainActor private func save() async {
        guard !working, let result, let request,
              let window = session.documentWindow?.attachedSheet ?? NSApp.keyWindow else { return }
        choosing = true
        let stem = (session.name as NSString).deletingPathExtension
        let destination = await ExportCoordinator.chooseDestination(name: stem + "-searchable.pdf", type: .pdf, window: window)
        choosing = false
        guard let destination else { return }
        let cancellation = WorkCancellation()
        token = cancellation
        activity = "Saving searchable PDF…"
        progress = 0
        let access = destination.startAccessingSecurityScopedResource()
        defer {
            if access { destination.stopAccessingSecurityScopedResource() }
            token = nil
        }
        do {
            try await Task.detached {
                try OCREngine.save(result, request: request, to: destination, cancellation: cancellation)
            }.value
            session.createdOCRPDF = destination
            session.ocrPresented = false
        } catch is CancellationError { error = "Save cancelled." }
        catch { self.error = error.localizedDescription }
    }
}
