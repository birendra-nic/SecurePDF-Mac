import AppKit
import PDFKit
import UniformTypeIdentifiers
import Darwin

enum DocumentError: Error, LocalizedError {
    case sourceOverwrite, symlinkDestination, destinationChanged, invalidPDF, invalidCommand, preservation(String), io(String)
    var errorDescription: String? {
        switch self {
        case .sourceOverwrite: return "The original document or imported image is protected, including aliases and hardlinks. Choose a different file name or folder."
        case .symlinkDestination: return "The destination is a symbolic link. Choose a regular file or a new file name."
        case .destinationChanged: return "The destination changed during export. Nothing was replaced. Choose Save As again."
        case .invalidPDF: return "This PDF could not be read safely, is locked, or exceeds the 100 MiB / 1,000-page limit. Try an unlocked, smaller PDF."
        case .invalidCommand: return "The selected page is no longer available. Select a page and try again."
        case .preservation(let reason): return reason
        case .io(let action): return "\(action) failed. Check available disk space and folder permissions, then try Save As in another folder."
        }
    }
}

struct FileIdentity: Equatable, Codable, Sendable {
    let device: UInt64
    let inode: UInt64
    init(_ info: stat) { device = UInt64(info.st_dev); inode = UInt64(info.st_ino) }
}
struct ProtectedSource: Codable, Sendable {
    let url: URL
    var encryptedSnapshot:URL? = nil
    let identity: FileIdentity
    init(url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw DocumentError.invalidPDF }
        self.url = url.resolvingSymlinksInPath().standardizedFileURL
        identity = FileIdentity(info)
    }
}

// The stage file and rename use the same opened parent directory. Never write
// through an existing destination inode (which may be readonly, linked or open).
enum AtomicOutput {
    private struct DestinationStamp: Equatable {
        let identity: FileIdentity
        let size: Int64
        let modifiedSeconds: Int
        let modifiedNanos: Int
        let changedSeconds: Int
        let changedNanos: Int
        init(_ info: stat) {
            identity = FileIdentity(info); size = info.st_size
            modifiedSeconds = info.st_mtimespec.tv_sec; modifiedNanos = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec; changedNanos = info.st_ctimespec.tv_nsec
        }
    }
    static func write(to destination: URL, source: ProtectedSource?, protectedCopies: [ProtectedSource] = [], cancellation: WorkCancellation,
                      requireNew: Bool = false, prepare: (URL) throws -> Void, beforeCommit: (() throws -> Void)? = nil) throws {
        // Foundation canonicalization may return /tmp for /private/tmp. /tmp is
        // itself a symlink, so opening that URL with O_NOFOLLOW fails. Resolve
        // the selected directory using POSIX realpath and keep its actual path;
        // destination-file symlink/hardlink checks below remain unchanged.
        let selectedParent = destination.deletingLastPathComponent()
        guard let resolvedParent = realpath(selectedParent.path, nil) else {
            throw DocumentError.io("Opening destination folder")
        }
        defer { free(resolvedParent) }
        let parent = URL(fileURLWithPath: String(cString: resolvedParent), isDirectory: true)
        let name = destination.lastPathComponent
        guard !name.isEmpty, name != ".", name != ".." else { throw DocumentError.io("Destination selection") }
        let sources = (source.map { [$0] } ?? []) + protectedCopies
        let destinationPath = String(cString: resolvedParent) + "/" + name
        if sources.contains(where: { protected in
            guard let directory = realpath(protected.url.deletingLastPathComponent().path, nil) else {
                return destination.standardizedFileURL.path == protected.url.standardizedFileURL.path
            }
            defer { free(directory) }
            return destinationPath == String(cString: directory) + "/" + protected.url.lastPathComponent
        }) { throw DocumentError.sourceOverwrite }
        let directory = Darwin.open(parent.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw DocumentError.io("Opening destination folder") }
        defer { Darwin.close(directory) }
        func stamp() throws -> DestinationStamp? {
            var info = stat()
            if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return nil }
                throw DocumentError.io("Checking destination")
            }
            // Compare saved identity even if the original was renamed/deleted.
            if sources.contains(where: { FileIdentity(info) == $0.identity }) { throw DocumentError.sourceOverwrite }
            if info.st_mode & S_IFMT == S_IFLNK { throw DocumentError.symlinkDestination }
            guard info.st_mode & S_IFMT == S_IFREG else { throw DocumentError.io("Replacing non-file destination") }
            return DestinationStamp(info)
        }
        let original = try stamp()
        if requireNew && original != nil { throw DocumentError.destinationChanged }
        try cancellation.check()
        let stageName = ".securepdf-export-\(UUID().uuidString).pdf"
        let fd = openat(directory, stageName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DocumentError.io("Creating temporary output") }
        Darwin.close(fd)
        defer { unlinkat(directory, stageName, 0) }
        let stage = parent.appendingPathComponent(stageName)
        try prepare(stage)
        try cancellation.check()
        let written = openat(directory, stageName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard written >= 0 else { throw DocumentError.io("Reading completed output") }
        let synced = fsync(written); Darwin.close(written)
        guard synced == 0 else { throw DocumentError.io("Flushing output to disk") }
        try beforeCommit?() // deterministic failure/concurrent-change injection in tests only
        try cancellation.check()
        guard try stamp() == original else { throw DocumentError.destinationChanged }
        if requireNew {
            guard linkat(directory, stageName, directory, name, 0) == 0 else { throw DocumentError.destinationChanged }
        } else {
            guard renameat(directory, stageName, directory, name) == 0 else { throw DocumentError.io("Committing output") }
        }
        // Rename is the commit point. Cancellation after this point is success.
    }
}

struct ExportRequest: Sendable {
    var source: ProtectedSource
    let snapshot: URL
    let pages: [PageState]
    let modified: Bool
    var sources: [UUID:ImportedSource] = [:]
    var protectedInputs: [ProtectedSource] = []
    var engineResources:URL? = nil

    var containsProtectedImports: Bool {
        pages.contains { page in
            page.sourceID.flatMap { sources[$0]?.requiresProtection } == true
        }
    }

    var requiresProtectedOutput: Bool {
        source.encryptedSnapshot != nil || containsProtectedImports
    }
}

enum ExportCoordinator {
    static let signatureWarning = "Existing digital signatures will no longer validate in an edited PDF export. Page restructuring may discard PDF labels, tagging and catalog extensions; preservation is limited to the tested PDFKit policy. Keep the original PDF and review the exported copy. The original file will not be changed."

    @MainActor static func chooseDestination(name: String, type: UTType, window: NSWindow) async -> URL? {
        let panel = NSSavePanel(); panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name
        return await withCheckedContinuation { continuation in
            panel.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
        }
    }
    @MainActor static func confirmSignatureChange(window: NSWindow) async -> Bool {
        let alert = NSAlert(); alert.alertStyle = .warning
        alert.messageText = "Edited export invalidates digital signatures"
        alert.informativeText = signatureWarning
        alert.addButton(withTitle: "Export Edited PDF"); alert.addButton(withTitle: "Cancel")
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0 == .alertFirstButtonReturn) }
        }
    }
    static func copyBytes(from source: URL, to target: URL, cancellation: WorkCancellation,
                          progress: @Sendable (Double) -> Void) throws {
        let input = try FileHandle(forReadingFrom: source), output = try FileHandle(forWritingTo: target)
        defer { try? input.close(); try? output.close() }
        let total = max(1, (try source.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 1)
        var count = 0
        while true {
            try cancellation.check()
            guard let data = try input.read(upToCount: 1024 * 1024), !data.isEmpty else { break }
            try output.write(contentsOf: data); count += data.count
            guard count <= 104857600 else { throw DocumentError.invalidPDF }
            progress(min(0.8, Double(count) / Double(total) * 0.8))
        }
    }
    static func verifyByteCopy(_ source:URL,_ stage:URL,cancellation:WorkCancellation)throws {
        let input=try FileHandle(forReadingFrom:source)
        defer {try? input.close()}
        let output=try FileHandle(forReadingFrom:stage)
        defer {try? output.close()}
        while true {
            try cancellation.check()
            let a=try input.read(upToCount:1_048_576) ?? Data()
            let b=try output.read(upToCount:1_048_576) ?? Data()
            guard a==b else {throw DocumentError.preservation("Copy verification failed. No destination was replaced. Check available disk space and try again.")}
            if a.isEmpty {return}
        }
    }
    static func build(_ request: ExportRequest, cancellation: WorkCancellation,
                      progress: @Sendable (Double) -> Void) throws -> PDFDocument {
        try cancellation.check()
        let inputs=try ExportSources(request,cancellation:cancellation),source=inputs.base
        guard !request.pages.isEmpty, request.pages.count <= 1000 else { throw DocumentError.invalidPDF }
        let originalLayout = source.pageCount == request.pages.count && request.pages.enumerated().allSatisfy { $0.element.sourceID == nil && $0.offset == $0.element.sourceIndex }
        let sameLayout = originalLayout && request.pages.allSatisfy { $0.contentID == nil }
        if !originalLayout { try PreservationPolicy.checkStructural(source,cancellation:cancellation) }
        let output = sameLayout ? source : PDFDocument()
        if !sameLayout { output.documentAttributes = source.documentAttributes }
        for (index, state) in request.pages.enumerated() {
            try cancellation.check()
            try autoreleasepool {
            guard state.sourceIndex >= 0, state.rotation >= 0, state.rotation < 360, state.rotation % 90 == 0 else { throw DocumentError.invalidCommand }
            let original=try inputs.page(state,cancellation:cancellation)
            let page: PDFPage
            if sameLayout { page = original }
            else {
                guard let copied = original.copy() as? PDFPage else { throw DocumentError.invalidPDF }
                page = copied; output.insert(page, at: index)
            }
            if let crop=state.crop{guard crop.valid,page.bounds(for:.mediaBox).insetBy(dx:-0.0001,dy:-0.0001).contains(crop.rect) else{throw DocumentError.invalidCommand};page.setBounds(crop.rect,for:.cropBox)}
            try DrawingCodec.apply(state.drawings,to:page)
            page.rotation = state.rotation
            }
            progress(Double(index + 1) / Double(request.pages.count) * 0.4)
        }
        if !sameLayout { try PageBookmark.install(from: inputs, in: output, pages: request.pages, cancellation: cancellation) }
        return output
    }
    static func export(_ request: ExportRequest, to destination: URL, cancellation: WorkCancellation,
                       progress: @escaping @Sendable (Double) -> Void,
                       beforeCommit: (() throws -> Void)? = nil, requireNew: Bool = false,
                       protection: PDFProtection? = nil, privateWorkingCopy: Bool = false) throws {
        if let protection {
            try PDFSecurity.protectedExport(request, to: destination, options: protection,
                                            cancellation: cancellation, progress: progress, beforeCommit: beforeCommit, requireNew: requireNew)
            return
        }
        if request.containsProtectedImports && !privateWorkingCopy { throw PDFSecurityError.protectionRequired }
        let compatibility:Bool
        if request.modified{
            compatibility=try request.pages.contains { $0.contentID != nil } || ([request.snapshot]+request.sources.values.map(\.snapshot)).contains{url in
                try cancellation.check();guard let pdf=PDFDocument(url:url) else{throw DocumentError.invalidPDF};return OfficeTextCompatibility.applies(pdf)
            }
        }else{compatibility=false}
        let snapshotProtection = try ProtectedSource(url: request.snapshot)
        let extraProtections = try request.sources.values.map { try ProtectedSource(url:$0.snapshot) } + request.sources.values.compactMap(\.original) + request.protectedInputs
        if let encrypted=request.source.encryptedSnapshot{
            guard !request.modified else{throw PDFSecurityError.protectionRequired}
            try AtomicOutput.write(to:destination,source:request.source,protectedCopies:[snapshotProtection]+extraProtections+[try ProtectedSource(url:encrypted)],cancellation:cancellation,requireNew:requireNew,prepare:{stage in
                try copyBytes(from:encrypted,to:stage,cancellation:cancellation,progress:progress)
                try verifyByteCopy(encrypted,stage,cancellation:cancellation)
            },beforeCommit:beforeCommit);progress(1);return
        }
        try AtomicOutput.write(to: destination, source: request.source, protectedCopies: [snapshotProtection] + extraProtections, cancellation: cancellation, requireNew: requireNew, prepare: { stage in
            let originals=try ExportSources(request,cancellation:cancellation)
            var changedDrawings=[Int]()
            var preservesForeignAnnotations = false
            if request.modified {
                for (index,state) in request.pages.enumerated() {
                    try cancellation.check()
                    let page = try originals.page(state, cancellation: cancellation)
                    if DrawingCodec.read(page) != state.drawings {changedDrawings.append(index)}
                    if !preservesForeignAnnotations && page.annotations.contains(where: { DrawingCodec.read($0) == nil && $0.type != "Popup" && $0.type != "Widget" }) {
                        preservesForeignAnnotations = true
                    }
                }
            }
            var expectedBookmarks: [PageBookmark]?
            if !request.modified {
                try copyBytes(from: request.snapshot, to: stage, cancellation: cancellation, progress: progress)
                try verifyByteCopy(request.snapshot,stage,cancellation:cancellation)
            } else {
                // A private parser instance, never the PDFView's live document.
                var sourceBoxPages=request.pages
                for i in sourceBoxPages.indices{sourceBoxPages[i].crop=nil}
                let sourceBoxRequest=ExportRequest(source:request.source,snapshot:request.snapshot,pages:sourceBoxPages,modified:request.modified,sources:request.sources,protectedInputs:request.protectedInputs,engineResources:request.engineResources)
                let pdf = try build(sourceBoxRequest, cancellation: cancellation, progress: progress)
                let sourcePDF = originals.base
                if sourcePDF.pageCount != request.pages.count || request.pages.enumerated().contains(where: {
                       $0.element.sourceID != nil || $0.offset != $0.element.sourceIndex
                   }) {
                    expectedBookmarks = try PageBookmark.read(pdf, cancellation: cancellation)
                }
                try cancellation.check()
                // PDFKit write is synchronous but off the main actor. A pending
                // cancellation is checked after it returns, before any commit.
                guard pdf.write(to: stage) else { throw DocumentError.io("Serializing edited PDF") }
                // This SDK can emit unused offset-zero in-use xref slots while
                // serializing fonts. Repair only this fresh native stage; unknown
                // xref formats and all unmodified byte copies remain untouched.
                try NativePDFOutput.repairReservedSlots(stage,onlyIfSupported:true)
                try TextMarkupAppearance.install(in:stage,models:request.pages.flatMap(\.drawings),cancellation:cancellation)
                if compatibility{try OfficeTextCompatibility.preserve(request,native:stage,cancellation:cancellation,progress:{progress(0.4+$0*0.3)})}
                if preservesForeignAnnotations {
                    try OfficeTextCompatibility.preserve(request,native:stage,cancellation:cancellation,progress:{progress(compatibility ? 0.7+$0*0.1 : 0.4+$0*0.2)},annotationsOnly:true)
                }
                // PDFKit can repaint unchanged text and regenerate field APs.
                // The Office/text provider already restores source streams.
                if !compatibility {
                    try OfficeTextCompatibility.preserve(request,native:stage,cancellation:cancellation,
                        progress:{progress(0.6+$0*0.21)},changedDrawings:changedDrawings)
                }
            }
            guard (try stage.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max)<=104857600 else{
                throw DocumentError.preservation("The exported PDF exceeds this editor's 100 MiB limit. Use smaller images or export fewer pages. The source and previous destination were not replaced.")
            }
            try cancellation.check(); progress(0.85)
            guard let reopened = PDFDocument(url: stage), reopened.pageCount == request.pages.count else { throw DocumentError.io("Verifying exported PDF") }
            if let expectedBookmarks, try PageBookmark.read(reopened, cancellation: cancellation) != expectedBookmarks {
                throw DocumentError.preservation("Bookmark verification failed. No destination was replaced.")
            }
            for (index, state) in request.pages.enumerated() {
                try cancellation.check()
                try autoreleasepool {
                let before=try originals.page(state,cancellation:cancellation)
                if request.modified{try DrawingCodec.apply(state.drawings,to:before)}
                guard let after = reopened.page(at: index) else { throw DocumentError.invalidPDF }
                try ExportValidation.verify(before, after, rotation: state.rotation, pageNumber: index + 1, cancellation: cancellation)
                if try request.modified && !ExportValidation.visuallyEquivalent(before,after,cancellation:cancellation){
                    throw DocumentError.preservation("Page appearance verification failed on page \(index+1). No destination was replaced. Keep the original and review the page fonts, images and annotations.")
                }
                }
                progress(0.85+Double(index+1)/Double(request.pages.count)*0.10)
            }
            if request.modified && request.pages.contains(where:{$0.crop != nil}){
                try CropBoxOutput.install(stage,pages:request.pages,cancellation:cancellation)
                guard let cropped=PDFDocument(url:stage),cropped.pageCount==request.pages.count else{throw DocumentError.io("Reopening cropped PDF")}
                if let expectedBookmarks, try PageBookmark.read(cropped, cancellation: cancellation) != expectedBookmarks {
                    throw DocumentError.preservation("Bookmark verification failed after cropping. No destination was replaced.")
                }
                for (i,state) in request.pages.enumerated(){
                    try cancellation.check()
                    guard let baseline=reopened.page(at:i),let final=cropped.page(at:i) else{throw DocumentError.invalidPDF}
                    let expected=state.crop?.rect ?? baseline.bounds(for:.cropBox)
                    guard ExportValidation.sameRectangle(final.bounds(for:.mediaBox),baseline.bounds(for:.mediaBox)),ExportValidation.sameRectangle(final.bounds(for:.cropBox),expected),final.rotation==state.rotation,PreservationPolicy.annotationsMatch(baseline,final) else{throw DocumentError.preservation("Crop geometry or annotation validation failed. No destination was replaced.")}
                }
            }
            progress(0.95)
        }, beforeCommit: beforeCommit)
        progress(1)
    }
}

// Ownership is transferred from the loading task to the main actor exactly once.
// This PDFDocument must never be accessed concurrently across those actors.
struct PreparedDocument: @unchecked Sendable {
    let root: URL
    let source: ProtectedSource
    let document: PDFDocument
    let pages: [PageState]
    let structuralIssue: String?
    var security:PDFSecurityInfo? = nil
}
enum DocumentLoader {
    static func load(_ url: URL, cancellation: WorkCancellation,
                     password:String?=nil,requireOwner:Bool=false,resources:URL?=nil,recoveryVersion:DraftVersion?=nil,progress: @escaping @Sendable (Double) -> Void) throws -> PreparedDocument {
        var source = try ProtectedSource(url: url)
        let info = try url.resourceValues(forKeys: [.fileSizeKey])
        guard (info.fileSize ?? Int.max) <= 104857600 else { throw DocumentError.invalidPDF }
        let root = try SecureFileAccess.workspace()
        do {
            let snapshot = root.appendingPathComponent("input.pdf")
            guard FileManager.default.createFile(atPath: snapshot.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw DocumentError.io("Creating private source copy") }
            try ExportCoordinator.copyBytes(from: url, to: snapshot, cancellation: cancellation, progress: {progress($0*0.5)})
            guard (try snapshot.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? Int.max <= 104857600 else { throw DocumentError.invalidPDF }
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: snapshot.path)
            try cancellation.check()
            try recoveryVersion?.verify(snapshot, token: cancellation)
            guard var pdf = PDFDocument(url:snapshot) else{throw DocumentError.invalidPDF}
            var security:PDFSecurityInfo?
            if pdf.isEncrypted{
                if (pdf.isLocked || requireOwner),password==nil{throw PDFSecurityError.passwordRequired}
                let unlocked=try PDFSecurity.run("pdf_unlock",source:snapshot,input:["password":password ?? ""],resources:resources,cancellation:cancellation,progress:{progress(0.5+$0*0.1)})
                defer{try? FileManager.default.removeItem(at:unlocked.root)}
                if requireOwner && !unlocked.info.owner{throw PDFSecurityError.ownerRequired}
                let encrypted=root.appendingPathComponent("original-encrypted.pdf")
                try FileManager.default.moveItem(at:snapshot,to:encrypted)
                try FileManager.default.copyItem(at:unlocked.output,to:snapshot)
                try FileManager.default.setAttributes([.posixPermissions:0o400],ofItemAtPath:snapshot.path)
                source.encryptedSnapshot=encrypted;security=unlocked.info
                guard let clear=PDFDocument(url:snapshot),!clear.isEncrypted,!clear.isLocked else{throw PDFSecurityError.failed("DECRYPTED_REOPEN_FAILED")};pdf=clear
            }
            guard pdf.pageCount>0,pdf.pageCount<=1000 else {throw DocumentError.invalidPDF}
            var structuralIssue: String?
            do { try PreservationPolicy.checkStructural(pdf,cancellation:cancellation) }
            catch is CancellationError {throw CancellationError()}
            catch { structuralIssue = error.localizedDescription }
            progress(0.65)
            var drawingCount=0,pointCount=0,placementBytes=0,placementPixels=0
            let pages = try (0..<pdf.pageCount).map { index -> PageState in
                try cancellation.check()
                return try autoreleasepool {
                guard let page = pdf.page(at: index) else { throw DocumentError.invalidPDF }
                // Form editing is not command-backed yet. Keep widgets read-only
                // in the canvas; export reconstructs from the untouched snapshot.
                let drawings=DrawingCodec.read(page)
                drawingCount+=drawings.count;pointCount+=drawings.reduce(0,{$0+$1.pointBudget});placementBytes+=drawings.reduce(0,{$0+($1.placement?.png?.count ?? 0)})
                placementPixels+=drawings.reduce(0,{$0+($1.placement?.decodedPixels ?? 0)})
                guard placementBytes<=16*1024*1024,placementPixels<=16*1024*1024 else{throw DocumentError.preservation("Stored image placements exceed the 16 MiB / 16 megapixel document budget. Keep the original and use a smaller PDF.")}
                guard drawings.count<=1000,drawingCount<=10000,pointCount<=200000 else{throw DocumentError.preservation("This PDF exceeds the drawing limit (1,000 per page / 10,000 per document / 200,000 ink points). Use a smaller PDF.")}
                if !drawings.isEmpty{
                    guard let canonical=page.copy() as? PDFPage else{throw DocumentError.invalidPDF}
                    try DrawingCodec.apply(drawings,to:canonical)
                    guard try ExportValidation.visuallyEquivalent(page,canonical,cancellation:cancellation) else{
                        throw DocumentError.preservation("A SecurePDF drawing has an appearance that cannot be restored safely. Keep the original and reopen it in its original editor; no document was replaced.")
                    }
                }
                PreservationPolicy.protectCanvas(page)
                progress(0.65+Double(index+1)/Double(pdf.pageCount)*0.35)
                return PageState(id: UUID(), sourceIndex: index, rotation: page.rotation, label: page.label, drawings:drawings,originalCrop:PageRectangle(page.bounds(for:.cropBox)))
                }
            }
            progress(1)
            return PreparedDocument(root: root, source: source, document: pdf, pages: pages, structuralIssue: structuralIssue,security:security)
        } catch { try? FileManager.default.removeItem(at: root); throw error }
    }
}
