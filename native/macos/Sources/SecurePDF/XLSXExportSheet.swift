import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct XLSXExportSheet: View {
    @ObservedObject var session: DocumentSession
    @State private var route = "auto"
    @State private var language = "eng"
    @State private var dateOrder = "dmy"
    @State private var range = ""
    @State private var includeVisuals = true
    @State private var office = false
    @State private var preview: XLSXPreview?
    @State private var tableID = ""
    @State private var token: WorkCancellation?
    @State private var choosing = false
    @State private var progress = 0.0
    @State private var activity = ""
    @State private var error: String?
    @State private var output: URL?

    private var busy: Bool { token != nil || choosing }
    private var positions: [Int]? { try? PageRanges.parse(range, count: session.pages.count) }
    private var table: XLSXTable? { preview?.model.tables.first { $0.id == tableID } }
    private var models: [String] { OCREngine.languages(resources: session.engineResources) }
    private var officeAvailable: Bool {
        OfficePDF.candidates(resources: session.engineResources).contains { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Export PDF to Excel").font(.title2.bold())
                Spacer()
                Label("Offline", systemImage: "lock.shield").foregroundStyle(.secondary)
            }
            Text(session.name).font(.headline).lineLimit(1)
            HStack {
                Picker("Provider", selection: $office) {
                    Text("Artifex (pdf2docx)").tag(false)
                    if officeAvailable { Text("Artifex → LibreOffice").tag(true) }
                }
                Picker("Route", selection: $route) {
                    Text("Automatic").tag("auto")
                    Text("Native text tables").tag("native")
                    Text("Scanned tables · OCR").tag("ocr")
                }
            }.disabled(busy)
            HStack {
                TextField("Pages, e.g. 1-3,5", text: $range).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Excel export page range")
                Button("All") { range = "1-\(session.pages.count)" }
                Button("Selected") { range = PageRanges.summary(session.selectedPositions) }
                    .disabled(session.selectedPositions.isEmpty)
                Picker("Dates", selection: $dateOrder) {
                    Text("Day / Month / Year").tag("dmy")
                    Text("Month / Day / Year").tag("mdy")
                    Text("Keep slash dates as text").tag("text")
                }
            }.disabled(busy)
            if route != "native" {
                Picker("OCR language", selection: $language) {
                    if models.contains("eng") { Text("English").tag("eng") }
                    if models.contains("hin") { Text("हिन्दी").tag("hin") }
                    if models.contains("eng") && models.contains("hin") { Text("English + हिन्दी").tag("eng+hin") }
                }.disabled(busy)
            }
            Toggle("Include separate source image sheets", isOn: $includeVisuals).disabled(busy)
            Text("Data sheets contain editable cells. Visual sheets contain source page images. Leading-zero and long identifiers remain text. Numeric/date types are inferred. Review all OCR values, especially amounts and account IDs.")
                .font(.caption).foregroundStyle(.secondary)
            if let preview {
                HStack {
                    Picker("Table", selection: $tableID) {
                        ForEach(preview.model.tables) { Text($0.name).tag($0.id) }
                    }
                    Text("\(preview.model.tables.count) tables").foregroundStyle(.secondary)
                }.disabled(busy)
                if let table {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading) {
                            Text("Source page \(table.page)").font(.headline)
                            XLSXSourcePreview(root: preview.workspace.root, page: table.page)
                        }.frame(width: 270)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(table.rows) rows × \(table.columns) columns · \(table.route == "ocr" ? "OCR" : "Native text")").font(.headline)
                            if let confidence = table.confidence {
                                Text("OCR mean confidence \(confidence, specifier: "%.1f") / 100. Review against the source.")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            XLSXGridPreview(table: table)
                        }
                    }.frame(maxHeight: .infinity)
                }
                if !preview.model.warnings.isEmpty {
                    ScrollView {
                        Text(preview.model.warnings.joined(separator: "\n")).font(.caption)
                            .foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 65)
                }
            } else {
                VStack(spacing: 10) {
                    Label("Review tables before export", systemImage: "tablecells")
                    Text("Up to 50 pages per job. Clear ruled scans are supported. Ambiguous or borderless scan grids may need a clearer source.")
                        .foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !PDFToXLSX.available(resources: session.engineResources) {
                Text("The offline Artifex table engine is unavailable. Restore the complete app or configured Python environment.").foregroundStyle(.red)
            }
            if route == "ocr" && models.isEmpty {
                Text("Offline OCR models are unavailable. Choose native text tables or restore the OCR runtime.").foregroundStyle(.red)
            }
            if positions == nil { Text("Enter valid page positions within 1–\(session.pages.count).").foregroundStyle(.red) }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled).font(.callout) }
            if let output { Text("Saved \(output.lastPathComponent).").foregroundStyle(.secondary) }
            VStack { if token != nil { ProgressView(activity, value: progress) } }.frame(height: 28)
            Divider()
            HStack {
                if let output {
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([output]) }.disabled(busy)
                }
                Spacer()
                Button(token == nil ? "Done" : "Cancel Job") {
                    if let token { token.cancel(); activity = "Cancelling…" }
                    else { session.xlsxExportPresented = false }
                }.keyboardShortcut(.cancelAction).disabled(choosing)
                Button("Extract and Preview") { Task { await extract() } }
                    .disabled(busy || positions == nil || !PDFToXLSX.available(resources: session.engineResources) || (route == "ocr" && models.isEmpty))
                Button("Save XLSX…") { Task { await save() } }
                    .disabled(busy || preview == nil).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 950, height: 700)
            .interactiveDismissDisabled(busy)
            .onAppear { range = session.selectedPositions.isEmpty ? "1-\(session.pages.count)" : PageRanges.summary(session.selectedPositions) }
            .onChange(of: route) { _ in reset() }
            .onChange(of: range) { _ in reset() }
            .onChange(of: language) { _ in reset() }
            .onChange(of: dateOrder) { _ in reset() }
            .onChange(of: includeVisuals) { _ in reset() }
            .onDisappear { token?.cancel() }
    }

    private func reset() { preview = nil; output = nil; error = nil }

    @MainActor private func extract() async {
        guard !busy, let positions else { return }
        reset()
        do {
            let request = try session.workingExportRequest()
            let options = XLSXOptions(pages: positions, route: route, language: language,
                                      dateOrder: dateOrder, includeVisuals: includeVisuals)
            let cancellation = WorkCancellation()
            token = cancellation
            defer { token = nil }
            preview = try await Task.detached {
                try PDFToXLSX.prepare(request, options: options, cancellation: cancellation) { value, message in
                    Task { @MainActor in
                        if token === cancellation { progress = value; activity = message }
                    }
                }
            }.value
            tableID = preview?.model.tables.first?.id ?? ""
        } catch is CancellationError { activity = "Extraction cancelled" }
        catch { self.error = error.localizedDescription }
    }

    @MainActor private func save() async {
        guard !busy, let preview, let window = NSApp.keyWindow, let type = UTType(filenameExtension: "xlsx") else { return }
        error = nil
        output = nil
        choosing = true
        let stem = (session.name as NSString).deletingPathExtension
        let destination = await ExportCoordinator.chooseDestination(name: stem + "-tables.xlsx", type: type, window: window)
        choosing = false
        guard let destination else { return }
        let cancellation = WorkCancellation()
        token = cancellation
        let office = office
        let access = destination.startAccessingSecurityScopedResource()
        defer { if access { destination.stopAccessingSecurityScopedResource() }; token = nil }
        do {
            try await Task.detached {
                try PDFToXLSX.save(preview, office: office, to: destination, cancellation: cancellation) { value, message in
                    Task { @MainActor in
                        if token === cancellation { progress = value; activity = message }
                    }
                }
            }.value
            output = destination
        } catch is CancellationError { activity = "Export cancelled. Destination preserved." }
        catch { self.error = error.localizedDescription }
    }
}

private struct XLSXSourcePreview: View {
    let root: URL
    let page: Int
    @State private var image: NSImage?
    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().accessibilityLabel("Source PDF page \(page)")
            } else { ProgressView("Loading source…") }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: page) {
                image = nil
                let path = root.appendingPathComponent("preview-\(page).png")
                if let data = await Task.detached(operation: { try? Data(contentsOf: path) }).value {
                    if !Task.isCancelled { image = NSImage(data: data) }
                }
            }
    }
}

private struct XLSXGridPreview: View {
    let table: XLSXTable
    var body: some View {
        let visibleRows = min(table.rows, 100)
        let visibleColumns = min(table.columns, 20)
        let cells = Dictionary(uniqueKeysWithValues: table.cells.map { ("\($0.row)-\($0.column)", $0) })
        VStack(alignment: .leading) {
            ScrollViewReader { reader in
                ScrollView([.horizontal, .vertical]) {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(130), spacing: 1), count: visibleColumns), spacing: 1) {
                    ForEach(0..<(visibleRows * visibleColumns), id: \.self) { index in
                        let row = index / visibleColumns
                        let column = index % visibleColumns
                        let cell = cells["\(row)-\(column)"]
                        VStack(alignment: .leading, spacing: 2) {
                            Text(cell?.raw ?? "").lineLimit(3)
                            if let cell {
                                Text("\(cell.kind)\(cell.rowSpan > 1 || cell.columnSpan > 1 ? " · merged \(cell.rowSpan)×\(cell.columnSpan)" : "")")
                                    .font(.system(size: 9)).foregroundStyle(.secondary)
                            }
                        }.padding(5).frame(width: 130, height: 60, alignment: .topLeading)
                            .background(row == 0 ? Color.accentColor.opacity(0.12) : Color(nsColor: .textBackgroundColor))
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("Row \(row + 1), column \(column + 1), \(cell?.raw ?? "merged or empty")")
                    }
                }.background(Color.secondary.opacity(0.2))
                }
                .onAppear { reader.scrollTo(0, anchor: .topLeading) }
                .onChange(of: table.id) { _ in reader.scrollTo(0, anchor: .topLeading) }
            }
            Text("Preview shows up to 100 rows and 20 columns. Export includes every extracted cell.").font(.caption)
        }
    }
}
