import Foundation

struct PageRangeError: LocalizedError {
    let reason: String
    let limit: Int
    var errorDescription: String? { "\(reason) Valid pages: 1-\(limit). Use 1-3,5,8-10." }
}
enum PageRanges {
    static func parse(_ text: String, count: Int) throws -> [Int] {
        func fail(_ reason: String) -> PageRangeError { PageRangeError(reason: reason, limit: count) }
        guard count > 0 else { throw fail("Open a document first.") }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw fail("Enter at least one page.") }
        var result = Set<Int>()
        for token in text.components(separatedBy: ",") {
            let parts = token.components(separatedBy: "-").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
                  let start = Int(parts[0]), let end = Int(parts.last!), start > 0, end > 0 else { throw fail("Malformed page range.") }
            guard start <= end else { throw fail("Ranges must be ascending.") }
            guard end <= count else { throw fail("Page is outside the document.") }
            result.formUnion(start...end)
        }
        return result.sorted()
    }
    static func summary(_ positions: [Int]) -> String {
        let values = Array(Set(positions)).sorted()
        var chunks: [String] = [], i = 0
        while i < values.count {
            let start = values[i]; var end = start
            while i + 1 < values.count && values[i + 1] == end + 1 { i += 1; end = values[i] }
            chunks.append(start == end ? "\(start)" : "\(start)-\(end)"); i += 1
        }
        return chunks.joined(separator: ",")
    }
}

struct PageEditCommand: Equatable, Sendable {
    let title: String
    let before: [PageState]
    let after: [PageState]
    let selectionBefore: Set<UUID>
    let selectionAfter: Set<UUID>
    let currentBefore: UUID?
    let currentAfter: UUID?
}

enum PageOrder {
    static func moving(_ pages: [PageState], selected: Set<UUID>, up: Bool) -> [PageState] {
        var result = pages
        guard result.count > 1 else { return result }
        // Scan towards the movement direction so each contiguous block crosses
        // exactly one adjacent unselected page. Boundary blocks remain still.
        if up {
            for i in 1..<result.count where selected.contains(result[i].id) && !selected.contains(result[i - 1].id) { result.swapAt(i, i - 1) }
        } else {
            for i in stride(from: result.count - 2, through: 0, by: -1) where selected.contains(result[i].id) && !selected.contains(result[i + 1].id) { result.swapAt(i, i + 1) }
        }
        return result
    }
}
