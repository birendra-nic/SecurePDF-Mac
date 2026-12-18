import AppKit
import PDFKit
import Darwin

enum CompressionPreset: String, CaseIterable, Identifiable {
    case lossless, detail, balanced, compact

    var id: Self { self }
    var title: String {
        switch self {
        case .lossless: return "Lossless cleanup"
        case .detail: return "High quality – 300 dpi"
        case .balanced: return "Balanced – 150 dpi"
        case .compact: return "Smallest – 96 dpi"
        }
    }
    var explanation: String {
        switch self {
        case .lossless: return "Recompress PDF streams and object tables. Image dimensions and quality stay intact."
        case .detail: return "Optimize eligible RGB/grayscale images to 300 dpi at their largest page placement, quality 90."
        case .balanced: return "Optimize eligible RGB/grayscale images to 150 dpi, quality 80. Fine scan details can soften."
        case .compact: return "Optimize eligible RGB/grayscale images to 96 dpi, quality 72. Review small scanned text carefully."
        }
    }
}

enum CompressionProfile: String, CaseIterable, Identifiable {
    case email, highQuality, web, print, legal
    var id: Self { self }
    var title: String {
        switch self {
        case .email: return "Balanced / Email"
        case .highQuality: return "High Quality / Lossless"
        case .web: return "Smallest / Web"
        case .print: return "Print / High Quality"
        case .legal: return "Legal Safe / Preserve"
        }
    }
    var mappedPreset: CompressionPreset {
        switch self {
        case .email: return .balanced
        case .web: return .compact
        case .print: return .detail
        case .highQuality, .legal: return .lossless
        }
    }
    var mappedImages: CompressionImages {
        switch mappedPreset {
        case .lossless: return .preserve
        case .detail: return .high
        case .balanced: return .balanced
        case .compact: return .smallest
        }
    }
    var explanation: String {
        switch self {
        case .email: return "A smaller copy for sharing and email."
        case .highQuality: return "Lossless cleanup preserves image pixels."
        case .web: return "Prioritize size for screen viewing. Review fine details."
        case .print: return "Retain more image detail for printing."
        case .legal: return "Use lossless cleanup with strict appearance verification. Signed, form and PDF/A documents require a separate preservation workflow."
        }
    }
}

enum CompressionImages: String, CaseIterable, Identifiable {
    case profile, preserve, high, balanced, smallest
    var id: Self { self }
    var title: String {
        switch self {
        case .profile: return "Use profile mapping"
        case .preserve: return "None / preserve images"
        case .high: return "High quality – 300 dpi"
        case .balanced: return "Balanced – 150 dpi"
        case .smallest: return "Smallest – 96 dpi"
        }
    }
    func preset(for profile: CompressionProfile) -> CompressionPreset {
        if profile == .legal { return .lossless }
        switch self {
        case .profile: return profile.mappedPreset
        case .preserve: return .lossless
        case .high: return .detail
        case .balanced: return .balanced
        case .smallest: return .compact
        }
    }
}

struct CompressionAnalysis: Decodable, Sendable {
    let inputBytes: Int
    let pageCount: Int
    let directImages: Int
    let eligibleImages: Int?
    let annotatedPages: Int
    let sampleHasText: Bool
    let estimates: [String: Int]
    let changedImages: Int
    let outputBytes: Int?
}

enum CompressionError: LocalizedError {
    case noSavings(Int, Int), rejected(String), visualChange(Int)

    var errorDescription: String? {
        switch self {
        case .noSavings(let before, let after):
            return "No size savings. Input: \(Self.size(before)); trial: \(Self.size(after)). Choose another preset or keep the original."
        case .visualChange(let page):
            return "Page \(page) failed the appearance check. Try Lossless cleanup or a preset that retains more detail."
        case .rejected(let code):
            switch code {
            case "PROTECTED_STRUCTURE": return "This PDF has forms, signature data or a PDF/A declaration. Compression is disabled to protect those structures."
            case "QPDF_REWRITE_FAILED", "QPDF_VALIDATION_FAILED": return "This PDF’s structure could not be safely rewritten. Keep the original, or export a fresh PDF from the source app and try again."
            case "NO_ELIGIBLE_IMAGES": return "No supported JPEG could be made smaller with this preset. Try Lossless cleanup."
            case "JOB_TIMEOUT", "COMPRESSION_TIMEOUT": return "Compression timed out. Try a smaller PDF or a range saved as a separate PDF."
            case "SECURITY_ENGINE_UNAVAILABLE": return "The local qpdf engine is unavailable. Rebuild the app with the bundled runtime."
            case "PDF_INPUT_LIMIT", "IMAGE_LIMIT": return "This PDF exceeds the compression limit of 100 MiB, 1,000 pages or the supported object/image count."
            default: return "The compressed PDF could not be verified (\(code)). Try Lossless cleanup or keep the original."
            }
        }
    }

    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

final class CompressionInput: @unchecked Sendable {
    let root: URL
    let request: ExportRequest
    let analysis: CompressionAnalysis
    let originalBytes: Int
    var source: URL { root.appendingPathComponent("input.pdf") }
    var candidate: URL { root.appendingPathComponent("verified.pdf") }

    init(root: URL, request: ExportRequest, analysis: CompressionAnalysis, originalBytes: Int) {
        self.root = root
        self.request = request
        self.analysis = analysis
        self.originalBytes = originalBytes
    }

    deinit { try? FileManager.default.removeItem(at: root) }
}

struct CompressionComparison: Sendable {
    let analysis: CompressionAnalysis
    let before: CGImage
    let after: CGImage
    let page: Int
}

enum PDFCompression {
    static func execute(_ command: String, root: URL, resources: URL?, preset: CompressionPreset? = nil, recipe: CompressionRecipe? = nil, timeout: Double = 120,
                        cancellation: WorkCancellation, progress: @escaping @Sendable (Double) -> Void) throws -> CompressionAnalysis {
        let job = EngineJob()
        let monitor = DispatchSource.makeTimerSource(queue: .global())
        monitor.schedule(deadline: .now(), repeating: .milliseconds(25))
        monitor.setEventHandler { if (try? cancellation.check()) == nil { job.cancel() } }
        monitor.resume()
        defer { monitor.cancel() }
        do {
            try cancellation.check()
            let data = try job.run(command: command, root: root, resources: resources ?? Bundle.main.resourceURL!,
                                   timeout: timeout, sensitiveInput: recipe.map { ["dpi": String($0.dpi), "quality": String($0.quality)] } ?? preset.map { ["preset": $0.rawValue] }, progress: progress)
            try cancellation.check()
            let response = try JSONDecoder().decode(EngineResponse.self, from: data)
            guard let result = response.result?.compression else { throw CompressionError.rejected("INVALID_RESPONSE") }
            return result
        } catch EngineError.cancelled { throw CancellationError() }
        catch EngineError.failed(let code) { throw CompressionError.rejected(code) }
    }

    static func prepare(_ request: ExportRequest, cancellation: WorkCancellation,
                        progress: @escaping @Sendable (Double) -> Void) throws -> CompressionInput {
        guard !request.requiresProtectedOutput else { throw PDFSecurityError.protectionRequired }
        let root = URL(fileURLWithPath: "/private/tmp/SPCompress-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let source = root.appendingPathComponent("input.pdf")
            try ExportCoordinator.export(request, to: source, cancellation: cancellation, progress: { progress($0 * 0.5) })
            let analysis = try execute("pdf_compression_analyze", root: root, resources: request.engineResources,
                                       cancellation: cancellation, progress: { progress(0.5 + $0 * 0.5) })
            let originalBytes = try request.snapshot.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? analysis.inputBytes
            return CompressionInput(root: root, request: request, analysis: analysis, originalBytes: originalBytes)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    static func trial(_ input: CompressionInput, preset: CompressionPreset, previewPage: Int, recipe: CompressionRecipe? = nil, timeout: Double = 120, cancellation: WorkCancellation,
                      progress: @escaping @Sendable (Double) -> Void) throws -> CompressionComparison {
        let manager = FileManager.default
        if manager.fileExists(atPath: input.candidate.path) { try manager.removeItem(at: input.candidate) }
        let output = input.root.appendingPathComponent("output.pdf")
        defer {
            for name in ["output.pdf", "cleanup.pdf", "images.pdf", "image.jpg", "image.png", "resized.jpg"] {
                _ = Darwin.unlink(input.root.appendingPathComponent(name).path)
            }
        }
        let result = try execute("pdf_compress", root: input.root, resources: input.request.engineResources, preset: preset, recipe: recipe, timeout: timeout,
                                 cancellation: cancellation, progress: { progress($0 * 0.65) })
        guard let bytes = result.outputBytes, bytes > 0, result.inputBytes == input.analysis.inputBytes else {
            throw CompressionError.rejected("SIZE_CHECK")
        }
        guard bytes < result.inputBytes else { throw CompressionError.noSavings(result.inputBytes, bytes) }
        guard let before = PDFDocument(url: input.source), let after = PDFDocument(url: output),
              before.pageCount == input.analysis.pageCount, after.pageCount == before.pageCount else {
            throw CompressionError.rejected("PAGE_COUNT")
        }
        var comparison: CompressionComparison?
        let preview = min(max(previewPage, 1), before.pageCount)
        for index in 0..<before.pageCount {
            try cancellation.check()
            try autoreleasepool {
                guard let a = before.page(at: index), let b = after.page(at: index) else { throw DocumentError.invalidPDF }
                try ExportValidation.verify(a, b, rotation: a.rotation, pageNumber: index + 1, cancellation: cancellation)
                guard try ExportValidation.visuallyEquivalent(a, b, cancellation: cancellation, downsampledImages: preset != .lossless) else {
                    throw CompressionError.visualChange(index + 1)
                }
                if index + 1 == preview {
                    let size = CGSize(width: 400, height: 440)
                    guard let old = a.thumbnail(of: size, for: .cropBox).cgImage(forProposedRect: nil, context: nil, hints: nil),
                          let new = b.thumbnail(of: size, for: .cropBox).cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                        throw CompressionError.rejected("PREVIEW_FAILED")
                    }
                    comparison = CompressionComparison(analysis: result, before: old, after: new, page: preview)
                }
            }
            progress(0.65 + 0.35 * Double(index + 1) / Double(before.pageCount))
        }
        try cancellation.check()
        guard let comparison else { throw DocumentError.invalidPDF }
        try manager.moveItem(at: output, to: input.candidate)
        return comparison
    }

    static func save(_ input: CompressionInput, to destination: URL, cancellation: WorkCancellation,
                     progress: @escaping @Sendable (Double) -> Void = { _ in }) throws {
        let request = input.request
        let protectedFiles = [request.snapshot, input.source, input.candidate] + request.sources.values.map(\.snapshot)
        let protections = try protectedFiles.map { try ProtectedSource(url: $0) }
            + request.protectedInputs + request.sources.values.compactMap(\.original)
        try AtomicOutput.write(to: destination, source: request.source, protectedCopies: protections, cancellation: cancellation) { stage in
            try ExportCoordinator.copyBytes(from: input.candidate, to: stage, cancellation: cancellation, progress: progress)
        }
    }
}
