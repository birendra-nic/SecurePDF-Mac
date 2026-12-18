import AppKit
import PDFKit

enum DOCXMode: String, CaseIterable, Identifiable, Sendable {
    case layout, visual, editable, artifex, artifexOffice, rtf
    var id: Self { self }
    var usesOffice: Bool { self == .artifexOffice || self == .rtf }
    var outputExtension: String { self == .rtf ? "rtf" : "docx" }
    var usesLayoutProvider: Bool { self == .layout || self == .artifex || usesOffice }
    var command: String {
        switch self {
        case .layout: return "pdf_docx_layout"
        case .artifex: return "pdf_docx_artifex"
        case .artifexOffice, .rtf: return "pdf_docx_artifex"
        default: return "pdf_docx_write"
        }
    }
    var title: String {
        switch self {
        case .layout: return "Layout-Preserving Editable"
        case .artifex: return "Artifex (pdf2docx)"
        case .artifexOffice, .rtf: return "Artifex → LibreOffice"
        case .visual: return "Exact Visual"
        case .editable: return "Best Effort Editable"
        }
    }
}

struct DOCXReport: Sendable {
    var officeChangedCharacters = 0
    var layoutWarnings: [String] = []
    var missingText: [Int] = []
    var ocrPages: [Int] = []
    var lowConfidenceWords = 0
    var containsPriorOCR = false
}

enum PDFToDOCX {
    private struct Plan: Encodable {
        let mode: String
        var pages: [[Int]] = []
    }

    static func convert(_ request: ExportRequest, mode: DOCXMode, language: String?, to destination: URL,
                        cancellation: WorkCancellation, progress: @escaping @Sendable (Double, String) -> Void) throws -> DOCXReport {
        guard !request.requiresProtectedOutput else { throw PDFSecurityError.protectionRequired }
        guard (1...500).contains(request.pages.count) else {
            throw DocumentError.preservation("DOCX conversion supports up to 500 pages. Export a smaller PDF range first.")
        }
        let workspace = try OCRWorkspace(shortName: mode.usesOffice)
        let root = workspace.root
        let input = root.appendingPathComponent("input.pdf")
        try ExportCoordinator.export(request, to: input, cancellation: cancellation,
                                     progress: { progress($0 * 0.15, "Preparing current PDF") })
        guard let pdf = PDFDocument(url: input), pdf.pageCount == request.pages.count else {
            throw DocumentError.invalidPDF
        }
        var report = DOCXReport()
        report.containsPriorOCR = (pdf.documentAttributes?[PDFDocumentAttribute.producerAttribute] as? String) == "SecurePDF OCR"
        if mode.usesLayoutProvider {
            guard pdf.pageCount <= 100 else {
                throw DocumentError.preservation("Layout-preserving export supports up to 100 pages. Export a smaller PDF range first.")
            }
        } else {
            var plan = Plan(mode: mode.rawValue)
            var stagedBytes = 0
            for index in 0..<pdf.pageCount {
                try cancellation.check()
                let number = index + 1
                progress(0.15 + 0.65 * Double(index) / Double(pdf.pageCount), "Converting page \(number) of \(pdf.pageCount)…")
                try autoreleasepool {
                    guard let page = pdf.page(at: index) else { throw DocumentError.invalidPDF }
                    if mode == .visual {
                        let box = page.bounds(for: .cropBox)
                        let swap = page.rotation % 180 != 0
                        let width = swap ? box.height : box.width
                        let height = swap ? box.width : box.height
                        guard width.isFinite, height.isFinite, min(width, height) > 0 else { throw DocumentError.invalidPDF }
                        let scale = min(1, 1584 / max(width, height))
                        guard min(width, height) * scale >= 100 else {
                            throw DocumentError.preservation("Page \(number) has an unsupported paper size or aspect ratio for Word.")
                        }
                        let dpi = Int(min(150, floor(72 * 4000 / max(width, height))))
                        guard dpi >= 1 else { throw DocumentError.invalidPDF }
                        let image = root.appendingPathComponent("docx-\(number).png")
                        try PDFPageExport.image(page, to: image,
                                                options: .init(format: .png, dpi: dpi, quality: 100, pattern: .pageOnly, ocrLanguage: nil),
                                                cancellation: cancellation)
                        stagedBytes += try image.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                        plan.pages.append([Int(width * scale * 20), Int(height * scale * 20)])
                    } else {
                        var value = page.string ?? ""
                        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           let language, let reference = pdf.documentRef?.page(at: number) {
                            defer {
                                for name in ["page.png", "report.json", "layer.pdf", "layer.tsv"] {
                                    try? FileManager.default.removeItem(at: root.appendingPathComponent(name))
                                }
                            }
                            try OCREngine.render(reference, to: root.appendingPathComponent("page.png"), cancellation: cancellation)
                            try OCREngine.execute("pdf_ocr_page", root: root, resources: request.engineResources,
                                                  language: language, cancellation: cancellation)
                            let result = try JSONDecoder().decode(OCRPageReport.self,
                                from: Data(contentsOf: root.appendingPathComponent("report.json")))
                            value = result.text
                            report.ocrPages.append(number)
                            report.lowConfidenceWords += result.lowConfidenceWords
                        }
                        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            report.missingText.append(number)
                            value = "[No editable text recovered from PDF page \(number)]"
                        }
                        guard value.utf8.count <= 1024 * 1024 else {
                            throw DocumentError.preservation("Extracted text on page \(number) exceeds 1 MiB.")
                        }
                        stagedBytes += value.utf8.count
                        try Data(value.utf8).write(to: root.appendingPathComponent("docx-\(number).txt"))
                        plan.pages.append([12240, 15840])
                    }
                }
                guard stagedBytes <= 96 * 1024 * 1024 else {
                    throw DocumentError.preservation("DOCX staging exceeds 96 MiB. Export a smaller PDF range first.")
                }
            }
            guard mode == .visual || report.missingText.count < pdf.pageCount else {
                throw DocumentError.preservation("No editable text was recovered. Enable OCR for scans, or use Exact Visual for a page-image copy.")
            }
            try JSONEncoder().encode(plan).write(to: root.appendingPathComponent("docx-plan.json"))
        }
        progress(mode.usesLayoutProvider ? 0.2 : 0.82, mode.usesLayoutProvider ? "Rebuilding Word page layout…" : "Packaging and verifying Word document…")
        let job = EngineJob()
        let monitor = DispatchSource.makeTimerSource(queue: .global())
        monitor.schedule(deadline: .now(), repeating: .milliseconds(50))
        monitor.setEventHandler { if (try? cancellation.check()) == nil { job.cancel() } }
        monitor.resume()
        defer { monitor.cancel() }
        do {
            try cancellation.check()
            _ = try job.run(command: mode.command, root: root,
                            resources: request.engineResources ?? Bundle.main.resourceURL!, timeout: mode.usesOffice ? 360 : 180, progress: { value in
                                if mode.usesOffice {
                                    progress(value, value >= 0.6 ? "Saving Word document with LibreOffice…" : "Converting with Artifex…")
                                }
                            })
            if mode.usesOffice {
                try cancellation.check()
                guard let provider = OfficePDF.candidates(resources: request.engineResources).first(where: {
                    FileManager.default.isExecutableFile(atPath: $0.path)
                }) else { throw EngineError.unavailable }
                progress(0.6, mode == .rtf ? "Writing Rich Text with LibreOffice…" : "Saving Word document with LibreOffice…")
                try FileManager.default.moveItem(at: root.appendingPathComponent("result.docx"),
                                                 to: root.appendingPathComponent("input.docx"))
                _ = try job.run(command: mode == .rtf ? "office_rtf_create" : "office_docx_resave", root: root,
                                resources: request.engineResources ?? Bundle.main.resourceURL!,
                                timeout: 190, officeProvider: provider, progress: { value in
                                    if mode == .rtf && value >= 0.65 { progress(0.8, "Reopening and verifying RTF…") }
                                })
                try FileManager.default.moveItem(at: root.appendingPathComponent("out/input.\(mode.outputExtension)"),
                                                 to: root.appendingPathComponent("result.\(mode.outputExtension)"))
                if mode == .artifexOffice {
                    let quality = try JSONDecoder().decode([String: Int].self,
                        from: Data(contentsOf: root.appendingPathComponent("office-docx-quality.json")))
                    report.officeChangedCharacters = quality["changedTextCharacters"] ?? 0
                }
            }
        } catch EngineError.cancelled { throw CancellationError() }
        catch EngineError.unavailable {
            throw DocumentError.preservation("The local conversion engine is unavailable. The Artifex runtime or LibreOffice provider is missing or damaged. Restore the complete SecurePDF app bundle or the configured local engine setup, then try again, or choose Exact Visual.")
        } catch EngineError.failed(let code) where mode == .rtf && code == "RTF_TEXT_CHANGED" {
            throw DocumentError.preservation("RTF verification found missing or changed text. Save an editable DOCX and compare it with the PDF.")
        } catch {
            try cancellation.check()
            if mode == .rtf {
                throw DocumentError.preservation("RTF conversion could not finish. Check the local engines, try a smaller PDF, or run OCR / Searchable PDF first for scans.")
            }
            let message = mode.usesOffice ?
                "The combined Artifex and LibreOffice conversion could not finish. Check that LibreOffice is installed and opens normally, or use Artifex (pdf2docx) alone." : mode == .artifex ?
                "Artifex could not convert this PDF. Check the local pdf2docx installation and its dependencies. For scanned pages, run OCR / Searchable PDF first, or choose Exact Visual." : mode.usesLayoutProvider ?
                "Layout conversion could not produce an editable DOCX. For scans, run OCR / Searchable PDF first, or choose Exact Visual." :
                "The offline Word writer could not package this document. Try a smaller PDF range."
            throw DocumentError.preservation(message)
        }
        if mode == .layout {
            report.layoutWarnings = try JSONDecoder().decode([String].self,
                from: Data(contentsOf: root.appendingPathComponent("docx-warnings.json")))
        }
        let protections = try ([request.snapshot] + request.sources.values.map(\.snapshot)).map { try ProtectedSource(url: $0) }
            + request.protectedInputs + request.sources.values.compactMap(\.original)
        try AtomicOutput.write(to: destination, source: request.source, protectedCopies: protections, cancellation: cancellation) { stage in
            try ExportCoordinator.copyBytes(from: root.appendingPathComponent("result.\(mode.outputExtension)"), to: stage,
                                            cancellation: cancellation, progress: { _ in })
        }
        progress(1, "\(mode.outputExtension.uppercased()) saved")
        return report
    }
}
