import Foundation

struct CompressionRecipe: Sendable, Equatable {
    let dpi: Int
    let quality: Int
    var title: String { "\(dpi) dpi · JPEG quality \(quality)" }
}

enum TargetSizeUnit: String, CaseIterable, Identifiable {
    case kb = "KB", mb = "MB"
    var id: Self { self }

    func bytes(_ text: String) throws -> Int {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = clean.split(separator: ".", omittingEmptySubsequences: false)
        guard clean.count <= 14, parts.count <= 2, !parts[0].isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              (parts.count == 1 || parts[1].count <= 3),
              let value = Decimal(string: clean, locale: Locale(identifier: "en_US_POSIX")) else {
            throw TargetCompressionError.invalidLimit
        }
        let exactBytes = value * Decimal(self == .kb ? 1000 : 1_000_000)
        guard exactBytes >= 1000, exactBytes <= 100_000_000 else { throw TargetCompressionError.invalidLimit }
        let bytes = NSDecimalNumber(decimal: exactBytes).intValue
        guard bytes >= 1000, bytes <= 100_000_000 else { throw TargetCompressionError.invalidLimit }
        return bytes
    }
}

enum TargetCompressionError: LocalizedError {
    case invalidLimit, alreadyFits, noVerifiedSavings
    var errorDescription: String? {
        switch self {
        case .invalidLimit: return "Enter a limit from 1 KB to 100 MB, with up to three decimal places. Use a dot for decimals."
        case .alreadyFits: return "The current PDF already fits this limit. You can keep it or run a profile trial for further savings."
        case .noVerifiedSavings: return "This limit could not be reached with the supported quality settings. No smaller output passed verification. Try a larger limit."
        }
    }
}

struct TargetCompressionResult: Sendable {
    let comparison: CompressionComparison
    let targetBytes: Int
    let attempts: Int
    let recipe: CompressionRecipe?
    let timeLimitReached: Bool
    var meetsTarget: Bool { (comparison.analysis.outputBytes ?? Int.max) <= targetBytes }
}

extension PDFCompression {
    // Ordered quality ladder. Every trial starts from the immutable input,
    // avoiding accumulated JPEG losses and assumptions of monotonic file size.
    static let targetRecipes: [CompressionRecipe] = [
        .init(dpi: 300, quality: 90), .init(dpi: 240, quality: 86),
        .init(dpi: 200, quality: 84), .init(dpi: 150, quality: 80),
        .init(dpi: 120, quality: 76), .init(dpi: 96, quality: 72),
        .init(dpi: 96, quality: 60)
    ]

    static func targetTrial(_ input: CompressionInput, targetBytes: Int, previewPage: Int,
                            cancellation: WorkCancellation,
                            progress: @escaping @Sendable (Double, String) -> Void) throws -> TargetCompressionResult {
        guard (1000...100_000_000).contains(targetBytes) else { throw TargetCompressionError.invalidLimit }
        let manager = FileManager.default
        let best = input.root.appendingPathComponent("target-best.pdf")
        try? manager.removeItem(at: input.candidate)
        guard input.analysis.inputBytes > targetBytes else { throw TargetCompressionError.alreadyFits }
        let started = ProcessInfo.processInfo.systemUptime
        var attempts = 0
        var selected: CompressionComparison?
        var selectedRecipe: CompressionRecipe?
        var timedOut = false
        var committed = false
        defer {
            try? manager.removeItem(at: best)
            if !committed { try? manager.removeItem(at: input.candidate) }
        }
        let recipes: [CompressionRecipe?] = [nil] + targetRecipes.map { Optional($0) }
        for recipe in recipes {
            try cancellation.check()
            let remaining = 120 - (ProcessInfo.processInfo.systemUptime - started)
            if remaining < 1 { timedOut = true; break }
            if recipe != nil && (input.analysis.eligibleImages ?? input.analysis.directImages) == 0 { break }
            attempts += 1
            let attempt = attempts
            let label = recipe?.title ?? "Lossless cleanup"
            do {
                let result = try trial(input, preset: recipe == nil ? .lossless : .compact, previewPage: previewPage,
                                       recipe: recipe, timeout: min(remaining, 110), cancellation: cancellation) { value in
                    progress((Double(attempt - 1) + value) / Double(recipes.count), "Trial \(attempt) of at most \(recipes.count) · \(label)")
                }
                guard let outputBytes = result.analysis.outputBytes else { throw CompressionError.rejected("SIZE_CHECK") }
                if outputBytes < (selected?.analysis.outputBytes ?? Int.max) {
                    try? manager.removeItem(at: best)
                    try manager.copyItem(at: input.candidate, to: best)
                    selected = result
                    selectedRecipe = recipe
                }
                // First verified fit retains the highest setting in this ladder.
                if outputBytes <= targetBytes { break }
            } catch CompressionError.noSavings { continue }
            catch CompressionError.visualChange { continue }
            catch CompressionError.rejected(let code) where ["JOB_TIMEOUT", "COMPRESSION_TIMEOUT"].contains(code) { timedOut = true; break }
        }
        try cancellation.check()
        guard let selected else { throw TargetCompressionError.noVerifiedSavings }
        try? manager.removeItem(at: input.candidate)
        try manager.moveItem(at: best, to: input.candidate)
        committed = true
        progress(1, "Target-size search complete")
        return TargetCompressionResult(comparison: selected, targetBytes: targetBytes, attempts: attempts,
                                       recipe: selectedRecipe, timeLimitReached: timedOut)
    }
}
