import AppKit
import PDFKit
import Darwin

// Structural fidelity is intentionally narrower than rotation of an intact PDF.
// Never silently break canonical fields, outline destinations or internal links.
struct TransferredPDF: @unchecked Sendable { let document: PDFDocument }

/// A local bookmark represented independently of any PDFKit document instance.
struct PageBookmark: Equatable {
    let title: String
    let page: Int?
    let point: CGPoint
    let zoom: CGFloat
    let children: [PageBookmark]

    static func read(_ document: PDFDocument, cancellation: WorkCancellation?) throws -> [Self] {
        guard let root = document.outlineRoot else { return [] }
        var remaining = 10_000
        func readChildren(_ parent: PDFOutline, depth: Int) throws -> [Self] {
            guard depth <= 64, parent.numberOfChildren <= remaining else { throw unsupported }
            return try (0..<parent.numberOfChildren).map { index in
                try cancellation?.check()
                remaining -= 1
                guard remaining >= 0, let item = parent.child(at: index), let title = item.label else { throw unsupported }
                let action = item.action
                guard action == nil || action is PDFActionGoTo else { throw unsupported }
                let destination = item.destination ?? (action as? PDFActionGoTo)?.destination
                var page: Int?
                if let destination {
                    guard let target = destination.page else { throw unsupported }
                    let number = document.index(for: target)
                    guard (0..<document.pageCount).contains(number) else { throw unsupported }
                    page = number
                } else if action != nil || item.numberOfChildren == 0 {
                    throw unsupported
                }
                return Self(title: title, page: page, point: destination?.point ?? .zero,
                            zoom: destination?.zoom ?? 0, children: try readChildren(item, depth: depth + 1))
            }
        }
        return try readChildren(root, depth: 0)
    }

    static func install(from inputs: ExportSources, in output: PDFDocument, pages: [PageState],
                        cancellation: WorkCancellation) throws {
        var positions: [UUID?: [Int: Int]] = [:]
        var order: [UUID?] = []
        for (index, page) in pages.enumerated() {
            let id = page.sourceID
            if positions[id] == nil { order.append(id) }
            if positions[id]?[page.sourceIndex] == nil {
                positions[id, default: [:]][page.sourceIndex] = index
            }
        }
        func append(_ bookmarks: [Self], to parent: PDFOutline, positions: [Int: Int]) throws {
            for bookmark in bookmarks {
                try cancellation.check()
                let item = PDFOutline()
                item.label = bookmark.title
                if let page = bookmark.page {
                    guard let index = positions[page], let target = output.page(at: index) else {
                        // Keep surviving descendants in order, without a dead destination.
                        try append(bookmark.children, to: parent, positions: positions)
                        continue
                    }
                    let destination = PDFDestination(page: target, at: bookmark.point)
                    destination.zoom = bookmark.zoom
                    item.destination = destination
                }
                try append(bookmark.children, to: item, positions: positions)
                if item.destination != nil || item.numberOfChildren > 0 {
                    parent.insertChild(item, at: parent.numberOfChildren)
                }
            }
        }
        let root = PDFOutline()
        for id in order {
            let source = try inputs.document(for: id, cancellation: cancellation)
            try append(read(source, cancellation: cancellation), to: root, positions: positions[id] ?? [:])
        }
        if root.numberOfChildren > 0 { output.outlineRoot = root }
    }

    private static var unsupported: DocumentError {
        .preservation("This PDF has bookmark actions or destinations that cannot be safely remapped. Use whole-document Save As to retain them.")
    }
}

enum PreservationPolicy {
    static func protectCanvas(_ page: PDFPage) {
        for annotation in page.annotations {
            if let kind=DrawingCodec.read(annotation)?.kind,kind == .note || kind.isPlacement{annotation.shouldDisplay=false}
            annotation.isReadOnly = true // canonical widget field flag
            let flags = (annotation.value(forAnnotationKey: .flags) as? NSNumber)?.intValue ?? 0
            annotation.setValue(NSNumber(value: flags | 64), forAnnotationKey: .flags) // PDF annotation ReadOnly
        }
    }
    static func annotationsMatch(_ before: PDFPage, _ after: PDFPage) -> Bool {
        // PDFKit materializes a companion /Popup for Text notes on save.
        // Compare semantic annotations rather than counting that UI companion.
        let a = before.annotations.filter { $0.type != "Popup" }, b = after.annotations.filter { $0.type != "Popup" }
        guard a.count == b.count else { return false }
        return zip(a,b).allSatisfy { x,y in
            if DrawingCodec.read(x) != nil || DrawingCodec.read(y) != nil{return DrawingCodec.equal(x,y)}
            return x.type == y.type && ExportValidation.sameRectangle(x.bounds,y.bounds) && x.contents == y.contents && x.url == y.url && x.fieldName == y.fieldName && x.widgetStringValue == y.widgetStringValue
        }
    }
    static func checkStructural(_ document: PDFDocument?, cancellation: WorkCancellation? = nil) throws {
        try cancellation?.check()
        guard let document, !document.isEncrypted else { throw DocumentError.invalidPDF }
        _ = try PageBookmark.read(document, cancellation: cancellation)
        for i in 0..<document.pageCount {
            try cancellation?.check()
            try autoreleasepool {
            guard let page = document.page(at: i) else { throw DocumentError.invalidPDF }
            for annotation in page.annotations {
                try cancellation?.check()
                if annotation.type == "Widget" {
                    throw DocumentError.preservation("This PDF contains form or signature fields. Page restructuring/partial export is blocked to protect field ownership. Use whole-document Save As; rotation retains the original field tree.")
                }
                if !["Text", "Popup", "Link"].contains(annotation.type ?? "") && DrawingCodec.read(annotation)==nil {
                    throw DocumentError.preservation("This PDF contains an annotation subtype not yet verified for page restructuring. Keep the original; use whole-document Save As or rotation. Text notes and external URI links are the tested structural-export subset.")
                }
                if annotation.destination != nil || (annotation.action != nil && !(annotation.action is PDFActionURL)) || (annotation.type == "Link" && annotation.url == nil && annotation.action == nil) {
                    throw DocumentError.preservation("This PDF contains internal or unsupported action links. Page restructuring is blocked until destination remapping is supported. Use whole-document Save As.")
                }
            }
            }
        }
    }
}

struct SplitReport: Sendable {
    var completed: [String] = []
    var pending: [String] = []
    var failure: String?
    var failedFile: String?
    var cancelled = false
    var summary: String {
        "\(completed.count) \(completed.count == 1 ? "file" : "files") created; \(pending.count) pending. " + (failedFile.map { "Failed file: \($0). " } ?? "") + (cancelled ? "Cancelled. " : "") + (failure ?? "")
    }
}
enum SplitCoordinator {
    static func filenames(stem: String, positions: [Int], pageCount: Int) -> [String] {
        let width = max(4, String(pageCount).count)
        // Source filename is already a single component; strip separators defensively.
        let safe = stem.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return positions.map { "\(safe)_page-\(String(format: "%0*d", width, $0)).pdf" }
    }
    static func split(_ request: ExportRequest, positions: [Int], stem: String, folder: URL,
                      cancellation: WorkCancellation, progress: @escaping @Sendable (Double) -> Void,
                      beforeFile: ((Int) throws -> Void)? = nil) -> SplitReport {
        do {return split(request,plan:try SplitPlan.individual(positions,stem:stem,count:request.pages.count),folder:folder,cancellation:cancellation,progress:progress,beforeFile:beforeFile)}
        catch {return SplitReport(failure:error.localizedDescription)}
    }
    static func split(_ request:ExportRequest,plan:SplitPlan,folder:URL,cancellation:WorkCancellation,
                      progress:@escaping @Sendable(Double)->Void,beforeFile:((Int)throws->Void)?=nil)->SplitReport {
        let names=plan.outputs.map(\.filename)
        var report = SplitReport(pending: names)
        do {
            try plan.validate(count:request.pages.count);try cancellation.check()
            if request.requiresProtectedOutput { throw PDFSecurityError.protectionRequired }
            // Fail the entire preflight on any collision. No unrelated file is removed.
            for name in names {
                try cancellation.check()
                var info = stat()
                if lstat(folder.appendingPathComponent(name).path, &info) == 0 { report.failedFile = name; throw DocumentError.preservation("A split filename already exists. Choose an empty folder or rename the existing files before starting. Nothing was overwritten.") }
            }
            for (index, output) in plan.outputs.enumerated() {
                try cancellation.check(); report.failedFile = names[index]; try beforeFile?(index)
                let destination = folder.appendingPathComponent(names[index])
                let single = ExportRequest(source: request.source, snapshot: request.snapshot, pages: output.positions.map{request.pages[$0-1]}, modified: true, sources:request.sources, protectedInputs:request.protectedInputs,engineResources:request.engineResources)
                try autoreleasepool { try ExportCoordinator.export(single, to: destination, cancellation: cancellation, progress: { _ in }, requireNew: true) }
                report.completed.append(names[index]); report.pending.removeFirst(); report.failedFile = nil
                progress(Double(index + 1) / Double(plan.outputs.count))
            }
        } catch is CancellationError { report.cancelled = true; report.failedFile = nil }
        catch { report.failure = error.localizedDescription }
        return report
    }
}

extension DocumentSession {
    func removeExtracted(ids: Set<UUID>, documentID expectedID: UUID?, revision expectedRevision: UInt64) throws {
        guard documentID == expectedID, revision == expectedRevision else {
            throw DocumentError.preservation("The document changed after export. The exported PDF is safe, but no pages were removed. Select the pages again.")
        }
        guard !ids.isEmpty, ids.count < pages.count, ids.isSubset(of: Set(pages.map(\.id))) else { throw DocumentError.invalidCommand }
        try recordEdit("Extract and Remove Pages", after: pages.filter { !ids.contains($0.id) })
    }
}
