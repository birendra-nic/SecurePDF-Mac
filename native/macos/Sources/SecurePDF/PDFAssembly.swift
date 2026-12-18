import Foundation
import PDFKit

struct ImportedSource: Sendable {
    let snapshot: URL
    let original: ProtectedSource?
    var requiresProtection = false
    var isContentVersion = false
}
struct SourcePageInfo: Sendable {
    let rotation: Int
    let label: String?
    let size: CGSize
    var drawings:[DrawingAnnotation] = []
    var originalCrop:PageRectangle? = nil
}
struct AssemblyInput: Identifiable, Sendable {
    let id: UUID
    let name: String
    let workspace: URL
    let source: ImportedSource
    let pages: [SourcePageInfo]
    let bytes: Int
    var range: String
    var positions: [Int] { get throws { try PageRanges.parse(range, count: pages.count) } }
    func states() throws -> [PageState] {
        try positions.map { position in
            let info=pages[position-1]
            return PageState(id:UUID(),sourceIndex:position-1,rotation:info.rotation,label:info.label,sourceID:id,drawings:info.drawings,originalCrop:info.originalCrop)
        }
    }
}
enum AssemblyPolicy {
    static let explanation = "Text notes and external web links are supported; other annotation subtypes are rejected until verified. Forms (including duplicate field names), signature fields, internal/action links and tagged structure are blocked. Local bookmarks follow included pages; bookmarks for omitted pages are excluded. Unsupported bookmark actions are rejected. Digital signatures cannot survive assembly. Title/author come from the first input; page labels are shown in the editor but catalog extensions are not guaranteed. Originals are preserved."
    static let maximumBytes=250 * 1024 * 1024
    static func checkCatalog(_ document: PDFDocument) throws {
        guard let catalog=document.documentRef?.catalog else { throw DocumentError.invalidPDF }
        for key in ["AcroForm","Perms","StructTreeRoot"] {
            var object:CGPDFObjectRef?
            if CGPDFDictionaryGetObject(catalog,key,&object) {
                throw DocumentError.preservation("This PDF contains forms/signature permissions or tagged structure. Insert/merge is blocked because that document structure cannot yet be safely preserved. Use a suitable untagged, non-form copy; keep the original.")
            }
        }
    }
    static func check(_ document: PDFDocument, cancellation: WorkCancellation? = nil) throws {
        try cancellation?.check()
        guard !document.isLocked, !document.isEncrypted else {
            throw DocumentError.preservation("Assembly requires an authenticated PDF working copy.")
        }
        try PreservationPolicy.checkStructural(document,cancellation:cancellation);try checkCatalog(document)
    }
    static func budget(_ inputs: [AssemblyInput], extraBytes: Int=0) throws {
        guard Set(inputs.map(\.id)).count==inputs.count else {throw DocumentError.invalidCommand}
        guard inputs.count <= 20, inputs.reduce(extraBytes,{$0+$1.bytes}) <= maximumBytes else {
            throw DocumentError.preservation("Use at most 20 input PDFs and 250 MiB combined input data. Choose fewer or smaller PDFs.")
        }
    }
}

struct InsertionPreparation: @unchecked Sendable {
    let document: PDFDocument
    let states: [PageState]
    let sources: [UUID:ImportedSource]
    let files: [URL]
    static func make(_ inputs: [AssemblyInput], states: [PageState], root: URL, source: ProtectedSource, base: URL,
                     cancellation: WorkCancellation, progress: @escaping @Sendable (Double)->Void) throws -> InsertionPreparation {
        var files:[URL]=[],sources:[UUID:ImportedSource]=[:],ids:[UUID:UUID]=[:]
        do {
            // A PDFKit-assembled canvas has no CGPDF catalog. Validate the immutable
            // original on this worker, including for second/subsequent insertions.
            guard let original=PDFDocument(url:base) else {throw DocumentError.invalidPDF}
            try AssemblyPolicy.checkCatalog(original)
            for (index,input) in inputs.enumerated() {
                try cancellation.check()
                let id=UUID(),url=root.appendingPathComponent("import-\(id).pdf")
                guard FileManager.default.createFile(atPath:url.path,contents:nil,attributes:[.posixPermissions:0o600]) else {throw DocumentError.io("Staging imported PDF")}
                files.append(url)
                try ExportCoordinator.copyBytes(from:input.source.snapshot,to:url,cancellation:cancellation,progress:{_ in})
                try FileManager.default.setAttributes([.posixPermissions:0o400],ofItemAtPath:url.path)
                sources[id]=ImportedSource(snapshot:url,original:input.source.original,requiresProtection:input.source.requiresProtection);ids[input.id]=id
                progress(Double(index+1)/Double(max(1,inputs.count))*0.25)
            }
            let next=try states.map { page -> PageState in
                guard let old=page.sourceID,let id=ids[old] else {throw DocumentError.invalidCommand}
                var value=page;value.sourceID=id;return value
            }
            let request=ExportRequest(source:source,snapshot:base,pages:next,modified:true,sources:sources)
            let document=try ExportCoordinator.build(request,cancellation:cancellation,progress:{progress(0.25+$0/0.4*0.70)})
            try cancellation.check();progress(1)
            return InsertionPreparation(document:document,states:next,sources:sources,files:files)
        } catch {for url in files {try? FileManager.default.removeItem(at:url)};throw error}
    }
}
enum AssemblyLoader {
    static func prepare(_ url: URL, cancellation: WorkCancellation, password: String? = nil, resources: URL? = nil, progress: @escaping @Sendable (Double)->Void = {_ in}) throws -> AssemblyInput {
        let access=url.startAccessingSecurityScopedResource()
        defer{if access {url.stopAccessingSecurityScopedResource()}}
        let prepared=try DocumentLoader.load(url,cancellation:cancellation,password:password,requireOwner:true,resources:resources,progress:progress)
        do {
            try AssemblyPolicy.check(prepared.document,cancellation:cancellation)
            let pages=try prepared.pages.enumerated().map { index,state -> SourcePageInfo in
                try cancellation.check()
                let box=prepared.document.page(at:index)!.bounds(for:.cropBox)
                return SourcePageInfo(rotation:state.rotation,label:state.label,size:box.size,drawings:state.drawings,originalCrop:PageRectangle(box))
            }
            return AssemblyInput(id:UUID(),name:url.lastPathComponent,workspace:prepared.root,
                                 source:ImportedSource(snapshot:prepared.root.appendingPathComponent("input.pdf"),original:prepared.source,requiresProtection:prepared.security?.encrypted == true),pages:pages,
                                 bytes:try prepared.root.appendingPathComponent("input.pdf").resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0,range:"1-\(pages.count)")
        } catch {try? FileManager.default.removeItem(at:prepared.root);throw error}
    }
    static func blank(size: CGSize, cancellation: WorkCancellation) throws -> AssemblyInput {
        guard size.width.isFinite,size.height.isFinite,size.width>0,size.height>0,size.width<=14400,size.height<=14400 else {
            throw DocumentError.preservation("Blank page dimensions must be positive and no larger than 14,400 PDF points on either side.")
        }
        let root=try SecureFileAccess.workspace()
        do {
            try cancellation.check()
            let page=PDFPage(),pdf=PDFDocument(),url=root.appendingPathComponent("blank.pdf")
            page.setBounds(CGRect(origin:.zero,size:size),for:.mediaBox);page.setBounds(CGRect(origin:.zero,size:size),for:.cropBox)
            pdf.insert(page,at:0)
            guard pdf.write(to:url) else {throw DocumentError.io("Creating blank page")}
            try FileManager.default.setAttributes([.posixPermissions:0o400],ofItemAtPath:url.path)
            return AssemblyInput(id:UUID(),name:"Blank page",workspace:root,source:ImportedSource(snapshot:url,original:nil),
                                 pages:[SourcePageInfo(rotation:0,label:nil,size:size,originalCrop:PageRectangle(CGRect(origin:.zero,size:size)))],bytes:try Data(contentsOf:url).count,range:"1")
        } catch {try? FileManager.default.removeItem(at:root);throw error}
    }
}
enum AssemblySheet: Identifiable {
    case move(Set<UUID>,Bool), insert, insertAt(UUID, Bool), blank, merge
    var id: String { switch self {case .move:return "move";case .insert, .insertAt:return "insert";case .blank:return "blank";case .merge:return "merge"} }
}

// Each export task owns all of its parsers. Never use live canvas documents.
final class ExportSources {
    let base: PDFDocument
    private let request: ExportRequest
    private var documents:[UUID:PDFDocument]=[:]
    init(_ request: ExportRequest, cancellation: WorkCancellation? = nil) throws {
        try cancellation?.check()
        guard let base=PDFDocument(url:request.snapshot),!base.isLocked,!base.isEncrypted else {throw DocumentError.invalidPDF}
        self.base=base;self.request=request
    }
    func document(for sourceID: UUID?, cancellation: WorkCancellation? = nil) throws -> PDFDocument {
        try cancellation?.check()
        guard let id = sourceID else { return base }
        if let existing = documents[id] { return existing }
        guard let source = request.sources[id], let parsed = PDFDocument(url: source.snapshot) else { throw DocumentError.invalidPDF }
        if source.isContentVersion {
            guard !parsed.isLocked, !parsed.isEncrypted else { throw DocumentError.invalidPDF }
            try AssemblyPolicy.checkCatalog(parsed)
        } else { try AssemblyPolicy.check(parsed, cancellation: cancellation) }
        documents[id] = parsed
        return parsed
    }

    func page(_ state: PageState, cancellation: WorkCancellation? = nil) throws -> PDFPage {
        let document = try document(for: state.effectiveSourceID, cancellation: cancellation)
        guard state.sourceIndex>=0,state.sourceIndex<document.pageCount,let page=document.page(at:state.sourceIndex) else {throw DocumentError.invalidCommand}
        return page
    }
}
