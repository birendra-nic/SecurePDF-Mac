import AppKit
import PDFKit

struct XLSXCell: Decodable, Sendable {
    let row: Int
    let column: Int
    let rowSpan: Int
    let columnSpan: Int
    let raw: String
    let kind: String
    let value: String
}
struct XLSXTable: Decodable, Identifiable, Sendable {
    var id: String { name }
    let name: String
    let page: Int
    let route: String
    let rows: Int
    let columns: Int
    let confidence: Double?
    let cells: [XLSXCell]
}
struct XLSXPage: Decodable, Sendable {
    let position: Int
    let pixelWidth: Int
    let pixelHeight: Int
}
struct XLSXModel: Decodable, Sendable {
    let version: Int
    let tables: [XLSXTable]
    let pages: [XLSXPage]
    let warnings: [String]
    let includeVisuals: Bool
}
struct XLSXOptions: Encodable, Sendable {
    let pages: [Int]
    let route: String
    let language: String
    let dateOrder: String
    let includeVisuals: Bool
}
struct XLSXPreview: Sendable {
    let workspace: OCRWorkspace
    let model: XLSXModel
    let request: ExportRequest
}

enum PDFToXLSX {
    static func available(resources: URL?) -> Bool {
        let resources = resources ?? Bundle.main.resourceURL!
        guard let data = try? Data(contentsOf: resources.appendingPathComponent("DevelopmentRuntime.json")),
              let config = try? JSONDecoder().decode([String: String].self, from: data),
              let path = config["artifexPython"] ?? config["pdf2docxTrialPython"] else { return false }
        let interpreter = path.hasPrefix("/") ? path : resources.deletingLastPathComponent().appendingPathComponent(path).path
        return FileManager.default.isExecutableFile(atPath: interpreter)
    }

    static func execute(_ command: String, root: URL, resources: URL?, cancellation: WorkCancellation,
                        provider: URL? = nil, progress: @escaping @Sendable (Double) -> Void) throws {
        let job = EngineJob()
        let monitor = DispatchSource.makeTimerSource(queue: .global())
        monitor.schedule(deadline: .now(), repeating: .milliseconds(30))
        monitor.setEventHandler { if (try? cancellation.check()) == nil { job.cancel() } }
        monitor.resume()
        defer { monitor.cancel() }
        do {
            try cancellation.check()
            _ = try job.run(command: command, root: root, resources: resources ?? Bundle.main.resourceURL!,
                            timeout: 300, officeProvider: provider, progress: progress)
            try cancellation.check()
        } catch EngineError.cancelled { throw CancellationError() }
        catch EngineError.failed(let code) {
            let messages = [
                "XLSX_NO_TABLES": "No editable table was found. Try OCR for a scanned page. Scanned extraction needs clear ruled rows and columns.",
                "XLSX_OCR_UNAVAILABLE": "The chosen offline OCR language or Tesseract runtime is unavailable. Restore the complete app or choose native text tables.",
                "XLSX_UNASSIGNED_OCR": "Some OCR words could not be assigned to cells safely. Crop a clearer table region or use a higher-quality scan.",
                "XLSX_IRREGULAR_SCAN_GRID": "The scan contains an ambiguous or irregular table grid. Try a clearer, straight scan.",
                "XLSX_NESTED_TABLE": "A nested table was detected. Export a simpler table region for reliable cell placement.",
                "JOB_TIMEOUT": "Excel export exceeded its time limit. Try fewer pages."
            ]
            throw DocumentError.preservation(messages[code] ??
                "Excel conversion could not complete (\(code)). Check the local engine or try fewer, clearer pages. The previous destination is protected.")
        } catch EngineError.unavailable {
            throw DocumentError.preservation("The offline Artifex table engine is unavailable. Restore the complete app or configured Python environment.")
        }
    }

    static func prepare(_ request: ExportRequest, options: XLSXOptions, cancellation: WorkCancellation,
                        progress: @escaping @Sendable (Double, String) -> Void) throws -> XLSXPreview {
        guard !request.requiresProtectedOutput else { throw PDFSecurityError.protectionRequired }
        guard (1...50).contains(options.pages.count) else {
            throw DocumentError.preservation("Select up to 50 pages per Excel extraction.")
        }
        try SplitPlan.validate(options.pages, count: request.pages.count)
        let workspace = try OCRWorkspace(shortName: true)
        let root = workspace.root
        try ExportCoordinator.export(request, to: root.appendingPathComponent("input.pdf"), cancellation: cancellation,
                                     progress: { progress($0 * 0.15, "Preparing current PDF…") })
        try JSONEncoder().encode(options).write(to: root.appendingPathComponent("xlsx-options.json"))
        try execute("pdf_xlsx_extract", root: root, resources: request.engineResources, cancellation: cancellation) {
            progress(0.15 + $0 * 0.85, "Extracting table cells…")
        }
        let data = try Data(contentsOf: root.appendingPathComponent("xlsx-model.json"))
        guard data.count <= 16 * 1024 * 1024 else { throw DocumentError.invalidPDF }
        let model = try JSONDecoder().decode(XLSXModel.self, from: data)
        guard model.version == 1, !model.tables.isEmpty else { throw DocumentError.invalidPDF }
        progress(1, "Review extracted cells")
        return XLSXPreview(workspace: workspace, model: model, request: request)
    }

    static func save(_ preview: XLSXPreview, office: Bool, to destination: URL,
                     cancellation: WorkCancellation, progress: @escaping @Sendable (Double, String) -> Void) throws {
        let workspace = try OCRWorkspace(shortName: true)
        let root = workspace.root
        try FileManager.default.copyItem(at: preview.workspace.root.appendingPathComponent("xlsx-model.json"),
                                         to: root.appendingPathComponent("xlsx-model.json"))
        if preview.model.includeVisuals {
            for page in preview.model.pages {
                try cancellation.check()
                let name = "preview-\(page.position).png"
                try FileManager.default.copyItem(at: preview.workspace.root.appendingPathComponent(name),
                                                 to: root.appendingPathComponent(name))
            }
        }
        progress(0.1, "Writing editable workbook…")
        try execute("pdf_xlsx_write", root: root, resources: preview.request.engineResources,
                    cancellation: cancellation, progress: { _ in })
        if office {
            guard let provider = OfficePDF.candidates(resources: preview.request.engineResources)
                .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
                throw DocumentError.preservation("LibreOffice is unavailable. Restore the helper or select Artifex (pdf2docx).")
            }
            progress(0.55, "Saving through LibreOffice Calc…")
            try FileManager.default.moveItem(at: root.appendingPathComponent("result.xlsx"), to: root.appendingPathComponent("input.xlsx"))
            try execute("office_xlsx_resave", root: root, resources: preview.request.engineResources,
                        cancellation: cancellation, provider: provider, progress: { _ in })
            try FileManager.default.moveItem(at: root.appendingPathComponent("out/input.xlsx"), to: root.appendingPathComponent("result.xlsx"))
        }
        progress(0.85, "Verifying cell values, types and merged ranges…")
        try execute("pdf_xlsx_verify", root: root, resources: preview.request.engineResources,
                    cancellation: cancellation, progress: { _ in })
        let request = preview.request
        let protections = try ([request.snapshot] + request.sources.values.map(\.snapshot)).map { try ProtectedSource(url: $0) }
            + request.protectedInputs + request.sources.values.compactMap(\.original)
        try AtomicOutput.write(to: destination, source: request.source, protectedCopies: protections, cancellation: cancellation) { stage in
            try ExportCoordinator.copyBytes(from: root.appendingPathComponent("result.xlsx"), to: stage,
                                            cancellation: cancellation, progress: { _ in })
        }
        progress(1, "Workbook saved")
    }
}
