import AppKit
import Darwin
import ImageIO
import PDFKit
import UniformTypeIdentifiers

struct OCRStatistics: Codable, Sendable {
    let words: Int
    let confidence: Double
    let lowConfidenceWords: Int
}
struct OCRPageReport: Decodable, Sendable {
    let text: String
    let words: Int
    let confidence: Double
    let lowConfidenceWords: Int
}
struct OCRResult: Sendable {
    let workspace: OCRWorkspace
    let pages: Int
    let skipped: Int
    let reports: [OCRPageReport]
    var text: String { reports.map(\.text).joined(separator: "\n\n") }
    var words: Int { reports.reduce(0) { $0 + $1.words } }
    var confidence: Double {
        let total = words
        return total == 0 ? 0 : reports.reduce(0) { $0 + $1.confidence * Double($1.words) } / Double(total)
    }
}
final class OCRWorkspace: @unchecked Sendable {
    let root: URL
    var output: URL { root.appendingPathComponent("output.pdf") }
    init(shortName: Bool = false) throws {
        let identity = UUID().uuidString
        root = URL(fileURLWithPath: "/private/tmp/SPOCR-" + (shortName ? String(identity.prefix(12)) : identity))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(at: root) }
}
enum OCREngine {
    static func languages(resources: URL? = nil) -> [String] {
        let resources = resources ?? Bundle.main.resourceURL!
        guard let data = try? Data(contentsOf: resources.appendingPathComponent("DevelopmentRuntime.json")),
              let config = try? JSONDecoder().decode([String: String].self, from: data),
              let helper = config["tesseract"], let models = config["tessdata"] else { return [] }
        let contents = resources.deletingLastPathComponent()
        let executable = helper.hasPrefix("/") ? helper : contents.appendingPathComponent(helper).path
        let directory = models.hasPrefix("/") ? URL(fileURLWithPath: models) : contents.appendingPathComponent(models)
        guard FileManager.default.isExecutableFile(atPath: executable) else { return [] }
        return ["eng", "hin"].filter { FileManager.default.isReadableFile(atPath: directory.appendingPathComponent($0 + ".traineddata").path) }
    }

    static func execute(_ command: String, root: URL, resources: URL?, language: String,
                        cancellation: WorkCancellation) throws {
        let job = EngineJob()
        let monitor = DispatchSource.makeTimerSource(queue: .global())
        monitor.schedule(deadline: .now(), repeating: .milliseconds(25))
        monitor.setEventHandler { if (try? cancellation.check()) == nil { job.cancel() } }
        monitor.resume()
        defer { monitor.cancel() }
        do {
            try cancellation.check()
            _ = try job.run(command: command, root: root, resources: resources ?? Bundle.main.resourceURL!,
                            timeout: 120, sensitiveInput: command == "pdf_ocr_page" ? ["language": language] : [:], progress: { _ in })
            try cancellation.check()
        } catch EngineError.cancelled { throw CancellationError() }
        catch EngineError.failed(let code) {
            throw DocumentError.preservation("Offline OCR could not complete (\(code)). Check that the bundled engine and chosen language models are available, or try fewer pages.")
        }
    }

    static func render(_ page: CGPDFPage, to url: URL, cancellation: WorkCancellation) throws {
        try cancellation.check()
        let crop = page.getBoxRect(.cropBox)
        guard crop.width > 0, crop.height > 0 else { throw DocumentError.invalidPDF }
        let rotated = page.rotationAngle % 180 != 0
        let width = rotated ? crop.height : crop.width
        let height = rotated ? crop.width : crop.height
        let scale = min(240 / 72, 4000 / max(width, height))
        let w = max(1, Int(ceil(width * scale))), h = max(1, Int(ceil(height * scale)))
        guard w * h <= 16_000_000,
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw DocumentError.io("Allocating OCR page image")
        }
        context.setFillColor(NSColor.white.cgColor)
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        context.fill(rect)
        context.interpolationQuality = .high
        // CGPDFPage's drawing transform can center a page at its natural
        // size in a larger rectangle. Scale the pixel grid explicitly so
        // the OCR image and the exported text layer cover the same crop.
        context.scaleBy(x: CGFloat(w) / width, y: CGFloat(h) / height)
        let pageRect = CGRect(x: 0, y: 0, width: width, height: height)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: pageRect, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        try cancellation.check()
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw DocumentError.io("Preparing OCR image")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw DocumentError.io("Writing OCR image") }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func recognize(_ request: ExportRequest, positions: [Int], language: String,
                          cancellation: WorkCancellation, progress: @escaping @Sendable (Double, String) -> Void) throws -> OCRResult {
        guard !request.requiresProtectedOutput else { throw PDFSecurityError.protectionRequired }
        guard ["eng", "hin", "eng+hin"].contains(language),
              language.split(separator: "+").allSatisfy({ languages(resources: request.engineResources).contains(String($0)) }) else {
            throw DocumentError.preservation("The selected offline OCR language model is unavailable. Rebuild the bundled OCR runtime.")
        }
        try SplitPlan.validate(positions, count: request.pages.count)
        let workspace = try OCRWorkspace(), root = workspace.root
        let input = root.appendingPathComponent("input.pdf")
        try ExportCoordinator.export(request, to: input, cancellation: cancellation, progress: { progress($0 * 0.1, "Preparing current PDF") })
        guard let document = PDFDocument(url: input), let parser = document.documentRef else { throw DocumentError.invalidPDF }
        try AssemblyPolicy.checkCatalog(document)
        var recognized: [Int] = [], reports: [OCRPageReport] = []
        var skipped = 0
        for (offset, position) in positions.enumerated() {
            try cancellation.check()
            progress(0.1 + 0.7 * Double(offset) / Double(positions.count), "OCR page \(position) · \(offset + 1) of \(positions.count)")
            guard let page = document.page(at: position - 1), let reference = parser.page(at: position) else { throw DocumentError.invalidPDF }
            if !(page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                skipped += 1
                continue
            }
            try autoreleasepool {
                try render(reference, to: root.appendingPathComponent("page.png"), cancellation: cancellation)
                try execute("pdf_ocr_page", root: root, resources: request.engineResources, language: language, cancellation: cancellation)
                let report = try JSONDecoder().decode(OCRPageReport.self, from: Data(contentsOf: root.appendingPathComponent("report.json")))
                guard reports.reduce(0, { $0 + $1.text.utf8.count }) + report.text.utf8.count <= 16 * 1024 * 1024 else {
                    throw DocumentError.preservation("OCR text exceeds the document budget. Choose fewer pages.")
                }
                reports.append(report)
                let layer = root.appendingPathComponent("layer.pdf")
                if report.words > 0 {
                    try FileManager.default.moveItem(at: layer, to: root.appendingPathComponent("layer-\(position).pdf"))
                    recognized.append(position)
                } else {
                    _ = Darwin.unlink(layer.path)
                }
                for name in ["page.png", "layer.tsv", "report.json"] { _ = Darwin.unlink(root.appendingPathComponent(name).path) }
            }
        }
        try JSONEncoder().encode(["positions": recognized]).write(to: root.appendingPathComponent("plan.json"))
        try execute("pdf_ocr_assemble", root: root, resources: request.engineResources, language: language, cancellation: cancellation)
        guard let result = PDFDocument(url: workspace.output), result.pageCount == document.pageCount else { throw DocumentError.invalidPDF }
        for index in 0..<document.pageCount {
            try cancellation.check()
            try autoreleasepool {
                let a = document.page(at: index)!, b = result.page(at: index)!
                guard a.rotation == b.rotation,
                      ExportValidation.sameRectangle(a.bounds(for: .mediaBox), b.bounds(for: .mediaBox)),
                      ExportValidation.sameRectangle(a.bounds(for: .cropBox), b.bounds(for: .cropBox)) else {
                    throw DocumentError.preservation("OCR could not preserve page \(index + 1) geometry. No searchable copy was saved.")
                }
                guard PreservationPolicy.annotationsMatch(a, b) else {
                    throw DocumentError.preservation("OCR could not verify annotations on page \(index + 1). No searchable copy was saved.")
                }
                guard try ExportValidation.visuallyEquivalent(a, b, cancellation: cancellation) else {
                    throw DocumentError.preservation("OCR could not verify the appearance of page \(index + 1). No searchable copy was saved.")
                }
            }
            progress(0.8 + 0.2 * Double(index + 1) / Double(document.pageCount), "Verifying unchanged page appearance")
        }
        return OCRResult(workspace: workspace, pages: recognized.count, skipped: skipped, reports: reports)
    }

    static func save(_ result: OCRResult, request: ExportRequest, to destination: URL, cancellation: WorkCancellation) throws {
        let paths = [request.snapshot, result.workspace.output] + request.sources.values.map(\.snapshot)
        let protections = try paths.map { try ProtectedSource(url: $0) } + request.protectedInputs + request.sources.values.compactMap(\.original)
        try AtomicOutput.write(to: destination, source: request.source, protectedCopies: protections, cancellation: cancellation) { stage in
            try ExportCoordinator.copyBytes(from: result.workspace.output, to: stage, cancellation: cancellation, progress: { _ in })
        }
    }
}
