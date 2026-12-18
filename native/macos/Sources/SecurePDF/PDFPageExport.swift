import AppKit
import PDFKit
import ImageIO
import UniformTypeIdentifiers
import Darwin

enum PageExportFormat: String, CaseIterable, Identifiable, Sendable {
    case png = "PNG", jpeg = "JPEG", tiff = "TIFF", text = "TXT"
    var id: Self { self }
    var suffix: String { self == .jpeg ? "jpg" : rawValue.lowercased() }
    var type: UTType {
        switch self {
        case .png: return .png
        case .jpeg: return .jpeg
        case .tiff: return .tiff
        case .text: return .plainText
        }
    }
}

enum PageExportPattern: String, CaseIterable, Identifiable, Sendable {
    case documentFirst = "Document_page-0001", pageFirst = "0001_Document", pageOnly = "page-0001"
    var id: Self { self }

    func filename(stem: String, position: Int, format: PageExportFormat) -> String {
        let allowed = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\"))
        let sanitized = stem.components(separatedBy: allowed).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        var name = ""
        for character in sanitized {
            if name.utf8.count + String(character).utf8.count > 160 { break }
            name.append(character)
        }
        if name.isEmpty { name = "document" }
        let number = String(format: "%04d", position)
        let base: String
        switch self {
        case .documentFirst: base = "\(name)_page-\(number)"
        case .pageFirst: base = "\(number)_\(name)"
        case .pageOnly: base = "page-\(number)"
        }
        return base + "." + format.suffix
    }
}

struct PageExportOptions: Sendable {
    let format: PageExportFormat
    let dpi: Int
    let quality: Int
    let pattern: PageExportPattern
    let ocrLanguage: String?
}

struct PageExportReport: Sendable {
    var files: SplitReport
    var selectable: [Int] = []
    var ocr: [Int] = []
    var embeddedOCR: [Int] = []
    var empty: [Int] = []
    var containsSecurePDFOCR = false
}

enum PDFPageExport {
    static func image(_ page: PDFPage, to url: URL, options: PageExportOptions,
                      cancellation: WorkCancellation) throws {
        let rotation = page.rotation
        page.rotation = 0
        defer { page.rotation = rotation }
        let crop = page.bounds(for: .cropBox)
        let scale = CGFloat(options.dpi) / 72
        let rotated = rotation % 180 != 0
        let width = ceil((rotated ? crop.height : crop.width) * scale)
        let height = ceil((rotated ? crop.width : crop.height) * scale)
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              width <= 12_000, height <= 12_000, width * height <= 24_000_000,
              let context = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw DocumentError.preservation("This page exceeds the 24 megapixel or 12,000 pixel edge limit. Choose a lower DPI.")
        }
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        let drawingWidth = rotated ? crop.height : crop.width
        let drawingHeight = rotated ? crop.width : crop.height
        context.scaleBy(x: width / drawingWidth, y: height / drawingHeight)
        switch rotation {
        case 90: context.translateBy(x: 0, y: crop.width); context.rotate(by: -.pi / 2)
        case 180: context.translateBy(x: crop.width, y: crop.height); context.rotate(by: .pi)
        case 270: context.translateBy(x: crop.height, y: 0); context.rotate(by: .pi / 2)
        default: break
        }
        // PDFPage.draw maps the selected box to the drawing origin.
        page.draw(with: .cropBox, to: context)
        try cancellation.check()
        guard let bitmap = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, options.format.type.identifier as CFString, 1, nil) else {
            throw DocumentError.io("Creating image output")
        }
        var properties: [CFString: Any] = [
            kCGImagePropertyDPIWidth: options.dpi, kCGImagePropertyDPIHeight: options.dpi,
            kCGImagePropertyOrientation: 1
        ]
        if options.format == .jpeg {
            properties[kCGImageDestinationLossyCompressionQuality] = Double(options.quality) / 100
        } else if options.format == .tiff {
            properties[kCGImagePropertyTIFFDictionary] = [kCGImagePropertyTIFFCompression: 5]
        }
        CGImageDestinationAddImage(destination, bitmap, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination),
              let reopened = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(reopened, 0, nil) as? [CFString: Any],
              info[kCGImagePropertyPixelWidth] as? Int == Int(width),
              info[kCGImagePropertyPixelHeight] as? Int == Int(height) else {
            throw DocumentError.io("Verifying image dimensions")
        }
    }

    static func run(_ request: ExportRequest, positions: [Int], stem: String, folder: URL,
                    options: PageExportOptions, cancellation: WorkCancellation,
                    progress: @escaping @Sendable (Double, String) -> Void) -> PageExportReport {
        let names = positions.map { options.pattern.filename(stem: stem, position: $0, format: options.format) }
        var report = PageExportReport(files: SplitReport(pending: names))
        do {
            guard !request.requiresProtectedOutput else { throw PDFSecurityError.protectionRequired }
            try SplitPlan.validate(positions, count: request.pages.count)
            guard (72...600).contains(options.dpi), (1...100).contains(options.quality) else { throw DocumentError.invalidCommand }
            for name in names {
                try cancellation.check()
                var info = stat()
                if lstat(folder.appendingPathComponent(name).path, &info) == 0 {
                    report.files.failedFile = name
                    throw DocumentError.preservation("A filename already exists. Choose a different folder or filename pattern.")
                }
            }
            let workspace = try OCRWorkspace()
            let snapshot = workspace.root.appendingPathComponent("input.pdf")
            try ExportCoordinator.export(request, to: snapshot, cancellation: cancellation,
                                         progress: { progress($0 * 0.15, "Preparing current PDF") })
            guard let document = PDFDocument(url: snapshot), document.pageCount == request.pages.count else {
                throw DocumentError.invalidPDF
            }
            report.containsSecurePDFOCR = (document.documentAttributes?[PDFDocumentAttribute.producerAttribute] as? String) == "SecurePDF OCR"
            let protections = try ([request.snapshot] + request.sources.values.map(\.snapshot)).map { try ProtectedSource(url: $0) }
                + request.protectedInputs + request.sources.values.compactMap(\.original)
            for (offset, position) in positions.enumerated() {
                try cancellation.check()
                report.files.failedFile = names[offset]
                progress(0.15 + 0.85 * Double(offset) / Double(positions.count), "Exporting page \(position)")
                try autoreleasepool {
                    guard let page = document.page(at: position - 1) else { throw DocumentError.invalidPDF }
                    let destination = folder.appendingPathComponent(names[offset])
                    var textKind: String?
                    try AtomicOutput.write(to: destination, source: request.source, protectedCopies: protections,
                                           cancellation: cancellation, requireNew: true) { stage in
                        if options.format != .text {
                            try image(page, to: stage, options: options, cancellation: cancellation)
                            return
                        }
                        var markedOCR: CGPDFBoolean = 0
                        if let dictionary = document.documentRef?.page(at: position)?.dictionary,
                           CGPDFDictionaryGetBoolean(dictionary, "SecurePDFOCRTextLayer", &markedOCR), markedOCR != 0 {
                            textKind = "embeddedOCR"
                        }
                        var text = page.string ?? ""
                        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           let language = options.ocrLanguage, let reference = document.documentRef?.page(at: position) {
                            let root = workspace.root
                            defer {
                                for name in ["page.png", "report.json", "layer.pdf", "layer.tsv"] {
                                    _ = Darwin.unlink(root.appendingPathComponent(name).path)
                                }
                            }
                            try OCREngine.render(reference, to: root.appendingPathComponent("page.png"), cancellation: cancellation)
                            try OCREngine.execute("pdf_ocr_page", root: root, resources: request.engineResources,
                                                  language: language, cancellation: cancellation)
                            let report = try JSONDecoder().decode(OCRPageReport.self, from: Data(contentsOf: root.appendingPathComponent("report.json")))
                            text = report.text
                            textKind = "ocr"
                        }
                        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            text = ""
                            textKind = "empty"
                        }
                        guard text.utf8.count <= 16 * 1024 * 1024 else {
                            throw DocumentError.preservation("Text on this page exceeds the 16 MiB export limit.")
                        }
                        try Data(text.utf8).write(to: stage)
                    }
                    if options.format == .text {
                        switch textKind {
                        case "ocr": report.ocr.append(position)
                        case "embeddedOCR": report.embeddedOCR.append(position)
                        case "empty": report.empty.append(position)
                        default: report.selectable.append(position)
                        }
                    }
                }
                report.files.completed.append(names[offset])
                report.files.pending.removeFirst()
                report.files.failedFile = nil
            }
            progress(1, "Export complete")
        } catch is CancellationError {
            report.files.cancelled = true
            report.files.failedFile = nil
        } catch { report.files.failure = error.localizedDescription }
        return report
    }
}
