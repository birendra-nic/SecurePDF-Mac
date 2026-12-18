import SwiftUI
import PDFKit
import UniformTypeIdentifiers

enum SecureFileAccess {
    private static let process: Result<RecoveryLease, Error> = Result {
        let store = try DraftStore(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("SecurePDF Workspaces v1", isDirectory: true))
        store.scavenge()
        return try store.createProcessWorkspace()
    }

    static func prepareWorkspaces() { _ = process }

    static func workspace() throws -> URL {
        let root = try process.get().directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }
    static func export(_ data: Data, to destination: URL, source: URL?) throws {
        let protected = try source.map { try ProtectedSource(url: $0) }
        try AtomicOutput.write(to: destination, source: protected, cancellation: WorkCancellation()) { stage in
            try data.write(to: stage)
        }
    }
}

extension DocumentSession {
    func moveToPosition(ids: Set<UUID>, position: Int, after: Bool, expectedID: UUID?, expectedRevision: UInt64) throws {
        try validateTargetRevision(documentID:expectedID,revision:expectedRevision)
        guard !busy,!transitionPending,!presentingSave,!presentingPageConfirmation,pages.indices.contains(position-1) else {throw DocumentError.invalidCommand}
        let next=try PageOrder.dropping(pages,ids:ids,target:PageDropTarget(id:pages[position-1].id,after:after))
        assemblySheet=nil
        try recordEdit(after ? "Move Pages After" : "Move Pages Before",after:next)
    }
    func insertPrepared(_ inputs: [AssemblyInput], at index: Int, expectedID: UUID?, expectedRevision: UInt64,
                        cancellation: WorkCancellation=WorkCancellation(), beforeCommit: (() throws -> Void)?=nil) async throws {
        try validateTargetRevision(documentID:expectedID,revision:expectedRevision)
        guard !busy,!transitionPending,!presentingSave,!presentingPageConfirmation,let root,let source=sourceReference,let snapshot=sourceSnapshot,index>=0,index<=pages.count else {throw DocumentError.invalidCommand}
        if sourceSecurity?.restricted == true { throw PDFSecurityError.ownerRequired }
        try requireStructuralSupport()
        let states=try inputs.flatMap {try $0.states()}
        guard !states.isEmpty,pages.count+states.count<=1000 else {throw DocumentError.preservation("The working PDF must contain at most 1,000 pages.")}
        let existingBytes=try importedSources.values.reduce(try snapshot.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0) {$0 + (try $1.snapshot.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0)}
        try AssemblyPolicy.budget(inputs,extraBytes:existingBytes)
        guard importedSources.count+inputs.count<=20 else {throw DocumentError.preservation("At most 20 imported sources can be retained in this document's history. Close/reopen an exported copy to begin a new session.")}
        busy=true;jobTitle="Preparing inserted pages";progress=0;ioCancellation=cancellation
        defer{busy=false;ioCancellation=nil}
        let prepared:InsertionPreparation
        do {prepared=try await withTaskCancellationHandler(operation:{
            try await Task.detached { try InsertionPreparation.make(inputs,states:states,root:root,source:source,base:snapshot,cancellation:cancellation) { value in
                Task { @MainActor in self.progress=value }
            } }.value
        },onCancel:{cancellation.cancel()})}
        catch is CancellationError {message="Insertion cancelled. Working pages and original source are unchanged.";throw CancellationError()}
        var committed=false
        defer{if !committed {for url in prepared.files {try? FileManager.default.removeItem(at:url)}}}
        var addedIndexes:[UUID:LogicalTextIndex]=[:]
        let resources=engineResources
        for (id,source) in prepared.sources{
            let value=try await Task.detached{()->LogicalTextIndex? in
                guard let pdf=PDFDocument(url:source.snapshot),OfficeTextCompatibility.applies(pdf) else{return nil}
                return try OfficeTextCompatibility.index(source.snapshot,resources:resources,cancellation:cancellation,progress:{_ in})
            }.value
            if let value{addedIndexes[id]=value}
        }
        try beforeCommit?();try cancellation.check()
        try validateTargetRevision(documentID:expectedID,revision:expectedRevision)
        for (i,state) in prepared.states.enumerated() {
            guard let page=prepared.document.page(at:i) else {throw DocumentError.invalidPDF}
            PreservationPolicy.protectCanvas(page);pageStorage[state.id]=page;pageOwners[state.id]=prepared.document
        }
        importedSources.merge(prepared.sources,uniquingKeysWith:{$1})
        var next=pages;next.insert(contentsOf:prepared.states,at:index)
        busy=false;assemblySheet=nil
        do {try recordEdit("Insert Pages",after:next,selection:Set(prepared.states.map(\.id)));logicalTextIndexes.merge(addedIndexes,uniquingKeysWith:{$1});committed=true}
        catch {
            for state in prepared.states {pageStorage[state.id]=nil;pageOwners[state.id]=nil}
            for id in prepared.sources.keys {importedSources[id]=nil};throw error
        }
    }
    func mergePrepared(_ inputs: [AssemblyInput], to destination: URL, protection: PDFProtection? = nil, cancellation: WorkCancellation=WorkCancellation(),
                       beforeCommit: (() throws -> Void)?=nil) async throws {
        guard !busy,!transitionPending,!presentingSave,!presentingPageConfirmation,inputs.count>=2,let first=inputs.first,let primary=first.source.original else {throw DocumentError.invalidCommand}
        try AssemblyPolicy.budget(inputs)
        let pages=try inputs.flatMap {try $0.states()}
        guard !pages.isEmpty,pages.count<=1000 else {throw DocumentError.preservation("Merge output must contain 1–1,000 pages.")}
        let request=ExportRequest(source:primary,snapshot:first.source.snapshot,pages:pages,modified:true,
                                  sources:Dictionary(uniqueKeysWithValues:inputs.map{($0.id,$0.source)}),protectedInputs:(sourceReference.map{[$0]} ?? []) + importedSources.values.compactMap(\.original),engineResources:engineResources)
        busy=true;jobTitle="Merging PDFs";progress=0;ioCancellation=cancellation
        let access=destination.startAccessingSecurityScopedResource()
        defer{if access {destination.stopAccessingSecurityScopedResource()};busy=false;ioCancellation=nil}
        do {try await withTaskCancellationHandler(operation:{
            try await Task.detached {
                try ExportCoordinator.export(request,to:destination,cancellation:cancellation,progress:{value in Task{@MainActor in self.progress=value}},beforeCommit:beforeCommit,protection:protection)
            }.value
        },onCancel:{cancellation.cancel()})}
        catch is CancellationError {message="Merge cancelled. Working pages, original sources and previous destination are unchanged.";throw CancellationError()}
        progress=1;message="Merged \(inputs.count) PDFs / \(pages.count) pages. Output validated and saved atomically; originals unchanged."
    }
}

@MainActor final class RecentFiles: ObservableObject {
    @Published var entries: [URL] = []
    private var bookmarks: [Data] = []
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults; reload() }
    func reload() {
        var resolved:[URL] = []; bookmarks = []
        for data in defaults.array(forKey: "recentBookmarks") as? [Data] ?? [] {
            var stale = false
            let scoped = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting], bookmarkDataIsStale: &stale)
            let ordinary = scoped == nil ? try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &stale) : nil
            guard let url = scoped ?? ordinary else { continue }
            let access = url.startAccessingSecurityScopedResource()
            let readable = FileManager.default.isReadableFile(atPath: url.path)
            let updated = stale ? Self.bookmark(for: url) : data
            if access { url.stopAccessingSecurityScopedResource() }
            if readable, let updated, !resolved.contains(url) { resolved.append(url); bookmarks.append(updated) }
        }
        if entries != resolved { entries = resolved }
        if defaults.array(forKey:"recentBookmarks") as? [Data] != bookmarks { defaults.set(bookmarks, forKey:"recentBookmarks") }
    }
    static func bookmark(for url: URL) -> Data? {
        let scoped = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        // Direct-distribution previews may lack bookmark scope entitlement.
        // Ordinary bookmarks convey no access grant; unreadable URLs are pruned.
        return scoped ?? (try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil))
    }
    func add(_ url: URL) {
        guard let data = Self.bookmark(for: url) else { return }
        if let index = entries.firstIndex(of: url) { bookmarks.remove(at: index) }
        bookmarks.insert(data, at: 0)
        defaults.set(Array(bookmarks.prefix(10)), forKey: "recentBookmarks")
        reload()
    }
}

enum UnsavedChoice { case save, discard, cancel }
enum PageRotationDirection: Sendable {
    case clockwise, counterclockwise
    var degrees: Int { self == .clockwise ? 90 : -90 }
}

@MainActor final class DocumentSession: NSObject, ObservableObject, PDFDocumentDelegate {
    @Published private(set) var document: PDFDocument?
    @Published private(set) var pages: [PageState] = []
    @Published private(set) var documentID: UUID?
    @Published private(set) var revision: UInt64 = 0
    @Published private(set) var isDirty = false
    @Published var name = "SecurePDF"
    @Published private(set) var workspaceMode: WorkspaceMode = .view
    @Published var creationChooserVisible = false
    @Published var findVisible = false
    @Published private(set) var findFocusRequest = 0
    @Published var selectionMenuRequested = false
    @Published var selectionRangeRequested = false
    var pageExportFormat: PageExportFormat = .png

    var canExportFormats: Bool { document != nil && !interactionBlocked && !requiresProtectedPageOutput }
    var canPrintFromMenu: Bool { document != nil && !interactionBlocked && canPrintProtected }

    func setWorkspaceMode(_ mode: WorkspaceMode) {
        guard workspaceMode != mode, !interactionBlocked else { return }
        workspaceMode = mode
        if mode != .annotate { drawingTool = .read; stopExistingTextMode() }
        if mode == .organize { sidebarVisible = true }
    }

    func chooseAnnotationTool(_ tool: DrawingTool, panel: AnnotationPanel? = nil) {
        guard document != nil, !editingBlocked else { return }
        stopExistingTextMode()
        setWorkspaceMode(.annotate)
        placementToolsVisible = panel == .placement
        basicAnnotationToolsVisible = panel == .markup
        drawingToolsVisible = panel == .drawing || (panel == nil && tool != .select && tool != .read && tool != .note)
        drawingTool = tool
    }

    func showFind() {
        guard document != nil, !interactionBlocked else { return }
        findVisible = true
        findFocusRequest += 1
    }

    func hideFind() {
        findVisible = false
        search("")
        if let window = documentWindow { window.makeFirstResponder(pdfView) }
    }

    func showPageExport(_ format: PageExportFormat) {
        guard canExportFormats else { return }
        pageExportFormat = format
        pageExportPresented = true
    }

    func beginPageSetup() {
        guard canPrintFromMenu else { return }
        NSPageLayout().runModal()
    }

    func fitPage() {
        guard !interactionBlocked, let page = pdfView.currentPage else { return }
        let viewport = pdfView.bounds.insetBy(dx: 12, dy: 12)
        let bounds = pdfView.convert(page.bounds(for: .cropBox), from: page)
        guard !viewport.isEmpty, !bounds.isEmpty else { return }
        let factor = pdfView.scaleFactor * min(viewport.width / bounds.width, viewport.height / bounds.height)
        guard factor.isFinite else { return }
        pdfView.autoScales = false
        pdfView.scaleFactor = min(pdfView.maxScaleFactor, max(pdfView.minScaleFactor, factor))
        pdfView.go(to: page)
        refreshZoomState()
    }

    func reversePageOrder() {
        guard pages.count > 1, !editingBlocked else { return }
        do { try recordEdit("Reverse Page Order", after: Array(pages.reversed())) }
        catch { presentOperationError(error) }
    }

    @Published var message = ""
    @Published var engineStatus = "Engine not checked"
    @Published private(set) var busy = false
    @Published private(set) var transitionPending = false
    @Published private(set) var presentingSave = false
    @Published var progress = 0.0
    @Published private(set) var jobTitle = "Processing"
    @Published var report: Data?
    @Published var matches: [PDFSelection] = []
    @Published private(set) var zoomScale: CGFloat = 1
    @Published private(set) var isFitToWindow = true
    private var scaleRefreshScheduled = false
    @Published var currentPage = 1
    @Published var selectedPageIDs: Set<UUID> = []
    @Published var rangeInput = ""
    @Published var rangeError: String?
    @Published var operationError: String?
    @Published var operationGuidance: OperationGuidance?
    @Published var presentationController: PDFPresentationController?
    @Published var textSupportPresented = false
    @Published private(set) var textEngineState: TextEngineState = .unchecked
    private var textCapabilityToken: WorkCancellation?
    var textEditingCapability: TextEditingCapability { textCapability(blocked: editingBlocked) }
    // A support dialog must not obscure the underlying document's restrictions.
    var textEditingSupportCapability: TextEditingCapability { textCapability(blocked: busy || transitionPending) }
    private func textCapability(blocked: Bool) -> TextEditingCapability {
        let protectedPage = pages.indices.contains(currentPage - 1) && pages[currentPage - 1].sourceID.flatMap { importedSources[$0]?.requiresProtection } == true
        return TextEditingCapability.evaluate(open: document != nil, blocked: blocked,
            protected: sourceSecurity != nil || prefersProtectedExport || protectedPage,
            retainedSources: importedSources.count, engine: textEngineState)
    }
    func checkTextEditingCapabilities() async {
        guard !busy, textCapabilityToken == nil else { return }
        let token = WorkCancellation(), resources = engineResources
        textCapabilityToken = token; textEngineState = .checking
        defer { if textCapabilityToken === token { textCapabilityToken = nil } }
        do {
            let value = try await withTaskCancellationHandler(operation: {
                try await Task.detached { try TextEditingCapabilityWorker.check(resources: resources, cancellation: token) }.value
            }, onCancel: { token.cancel() })
            try token.check(); textEngineState = .ready(value)
        } catch is CancellationError { textEngineState = .unchecked }
        catch { textEngineState = .unavailable(TextEditingGuidance.error(error)) }
    }
    func cancelTextCapabilityCheck() { textCapabilityToken?.cancel() }
    func dismissOperationGuidance() { operationError = nil; operationGuidance = nil }
    func chooseAnotherExistingTextTarget() {
        dismissOperationGuidance(); existingTextDraft = nil; pdfView.clearSelection()
        beginExistingText()
    }
    func presentTextEditingError(_ error: Error) {
        if error is CancellationError { message = "Text target check cancelled."; return }
        presentOperationError(TextEditingGuidance.error(error))
    }
    @Published var ocrPresented = false
    var createdOCRPDF: URL?
    @Published var xlsxExportPresented = false
    @Published var pptxExportPresented = false
    @Published var docxExportPresented = false
    @Published var rtfExportPresented = false
    @Published var pageExportPresented = false
    @Published var compressionPresented = false
    @Published var splitPresented = false
    @Published var extractPresented = false
    @Published private(set) var presentingPrint = false
    @Published var officeCreatePresented=false
    var createdOfficePDF:URL?
    @Published var textCreatePresented=false
    var createdTextPDF:URL?
    @Published var imageCreatePresented=false
    var createdImagePDF:URL?
    @Published var assemblySheet: AssemblySheet?
    @Published var pageDrag: PageDragContext?
    @Published var presentingPageConfirmation = false
    @Published var inspectorVisible = false
    @Published var sidebarVisible = true
    @Published var sourceSecurity:PDFSecurityInfo?
    @Published var presentingPassword=false
    private var prefersProtectedExport=false
    @Published var cropEditor:CropDraft?
    @Published var decorationEditor:DecorationDraft?
    @Published var placementToolsVisible=false
    @Published var placementEditor:PlacementDraft?
    private var placementSources:[ProtectedSource]=[]
    private var placementImportedBytes=0
    @Published var redactionPresented = false
    @Published var drawingToolsVisible = false
    @Published var basicAnnotationToolsVisible = false
    @Published var hasTextSelection = false
    @Published var annotationColor=DrawingColor(r:1,g:0.75,b:0.05)
    @Published var annotationOpacity:Double=0.5
    @Published var noteEditor:NoteEditDraft?
    @Published var drawingTool:DrawingTool = .read { didSet { stopExistingTextMode(); drawingController?.cancelGesture(); if drawingTool == .read { selectedDrawing=nil }; pdfView.needsDisplay=true } }
    @Published var drawingStyle=DrawingStyle()
    @Published var selectedDrawing:DrawingTarget?
    var drawingController:DrawingController?
    private var selectionAnchor: UUID?
    private var structuralIssue: String?
    private var pageStorage: [UUID: PDFPage] = [:]
    private var cropCanvasRoots:[URL]=[]
    let engineResources:URL?
    private var logicalTextIndexes:[UUID:LogicalTextIndex]=[:]
    private static let baseTextID=UUID(uuidString:"00000000-0000-0000-0000-000000000000")!
    private var logicalTextFailure:String?
    private var logicalSearchTask:Task<Void,Never>?
    private var logicalSearchToken:WorkCancellation?
    private var searchEpoch=UUID()
    private var pageOwners: [UUID: PDFDocument] = [:]
    private var importedSources: [UUID: ImportedSource] = [:]
    var protectedOfficeInputs:[ProtectedSource]{
        let originals=[sourceReference].compactMap{$0}+importedSources.values.compactMap(\.original)+recoveredProtections
        let snapshots=([sourceSnapshot].compactMap{$0}+importedSources.values.map(\.snapshot)).compactMap{try? ProtectedSource(url:$0)}
        return originals+snapshots
    }
    var outputSourceProtections:[ProtectedSource] {
        [sourceReference].compactMap{$0}+importedSources.values.compactMap(\.original)+placementSources+recoveredProtections
    }
    let pdfView = WorkspacePDFView()
    private var navigationEpoch: UInt64 = 0
    private var tracksCanvasPageChanges = true
    private var canvasEventMonitor: Any?
    let recents:RecentFiles
    private let draftStore: DraftStore?
    private let recoveryEnabled: Bool
    @Published var previewsSuspended = false
    weak var tabLifecycle: ApplicationLifecycle?
    var restorableSource: ProtectedSource? {
        guard !isDirty, !requiresPageRebuild, !recoveredUnsaved, sourceSecurity == nil,
              outputReviewContext == nil, document != nil else { return nil }
        return sourceReference
    }
    var openInNewWindow: ((URL) -> Void)?
    var openOutputInNewTab:((PDFOutputReview)->Void)?
    var outputReviewTask:Task<Void,Never>?
    @Published var latestPDFOutput:PDFOutputReview?
    @Published var outputReviewContext:PDFOutputReview?
    private var draft: RecoveryLease?
    private var draftTask: Task<Void, Never>?
    private var draftToken: WorkCancellation?
    private var writingDraft: WorkCancellation?
    private var recoveredUnsaved = false
    private var recoveredProtections: [ProtectedSource] = []
    @Published private(set) var recoveryStatus = ""
    @Published private(set) var recoveryRetryAvailable = false
    @Published var recoveryPresented = false
    @Published private(set) var recoveryRecords: [DraftRecord] = []

    func showRecovery() {
        recoveryRecords = draftStore?.records() ?? []
        recoveryPresented = true
    }

    func showRecoveryIfAvailable() {
        recoveryRecords = draftStore?.records() ?? []
        if !recoveryRecords.isEmpty { recoveryPresented = true }
    }

    func discardRecovery(_ record: DraftRecord) -> Bool {
        guard let lease = draftStore?.claim(record.id),
              (try? lease.record(record.id))?.versions == record.versions else { return false }
        lease.discard()
        recoveryRecords = draftStore?.records() ?? []
        return !FileManager.default.fileExists(atPath: lease.directory.path)
    }


    let editUndoManager = UndoManager()
    private(set) var history = EditHistory()
    private(set) var sourceReference: ProtectedSource?
    private(set) var sourceSnapshot: URL?
    private var originalPages: [PageState] = []
    private var savedPages: [PageState] = []
    private var root: URL?
    private var job: Task<Void, Never>?
    private var ioCancellation: WorkCancellation?
    private var matchIndex = 0
    private var searchQuery = ""
    weak var documentWindow: NSWindow?
    @Published var existingTextDraft: ExistingTextDraft?
    @Published var existingTextClickMode = false
    var textEditController: TextEditingController?
    // Immutable parser-backed content versions. PageState carries the chosen
    // version; all edit categories consequently use the same value commands.
    private var contentDocuments: [UUID: PDFDocument] = [:]
    var modifiedFromSource: Bool { requiresPageRebuild }
    private var requiresPageRebuild: Bool { pages != originalPages }
    var interactionBlocked: Bool { presentationController != nil || operationError != nil || textSupportPresented || redactionPresented || existingTextDraft != nil || recoveryPresented || presentingPassword || busy || decorationEditor != nil || cropEditor != nil || placementEditor != nil || noteEditor != nil || transitionPending || presentingSave || presentingPageConfirmation || assemblySheet != nil || pageExportPresented || docxExportPresented || rtfExportPresented || pptxExportPresented || xlsxExportPresented || ocrPresented || compressionPresented || splitPresented || extractPresented || presentingPrint || imageCreatePresented || textCreatePresented || officeCreatePresented }
    var canUndo: Bool { history.canUndo && !interactionBlocked }
    var canRedo: Bool { history.canRedo && !interactionBlocked }
    var canRotateCurrentPage: Bool { !editingBlocked && pages.indices.contains(currentPage - 1) && document != nil }
    var currentPageRotation: Int? { pages.indices.contains(currentPage - 1) ? pages[currentPage - 1].rotation : nil }

    override convenience init() {self.init(recentFiles:RecentFiles())}
    init(recentFiles:RecentFiles,engineResources:URL?=nil,draftStore:DraftStore?=nil,recoveryEnabled:Bool=false) {
        self.draftStore = draftStore
        self.recoveryEnabled = recoveryEnabled || draftStore != nil
        self.engineResources=engineResources
        recents=recentFiles
        super.init()
        editUndoManager.groupsByEvent = false
        pdfView.userInteracted = { [weak self] in self?.navigationEpoch &+= 1; self?.tracksCanvasPageChanges = true; DispatchQueue.main.async{self?.drawingController?.refreshOverlay()} }
        // PDFKit's nested clip view/scrollers consume events before PDFView.
        // Observe only this window's canvas events so real scrolling resumes
        // native page tracking, while delayed programmatic layout cannot jump IDs.
        canvasEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .keyDown]) { [weak self] event in
            guard let self, let window = self.pdfView.window, event.window === window else { return event }
            let inCanvas = self.pdfView.bounds.contains(self.pdfView.convert(event.locationInWindow, from:nil))
            let responder = window.firstResponder as? NSView
            let keyboardInCanvas = responder === self.pdfView || responder?.isDescendant(of:self.pdfView) == true
            if (event.type == .keyDown ? keyboardInCanvas : inCanvas) { self.pdfView.userInteracted?() }
            return event
        }
        pdfView.logicalCopy = { [weak self] in self?.copyEditedLogicalSelection() }
        drawingController=DrawingController(session:self)
        textEditController = TextEditingController(session: self)
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        NotificationCenter.default.addObserver(self, selector: #selector(textSelectionChanged), name: .PDFViewSelectionChanged, object: pdfView)
        NotificationCenter.default.addObserver(self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: pdfView)
        NotificationCenter.default.addObserver(self, selector: #selector(scaleChanged), name: .PDFViewScaleChanged, object: pdfView)
    }
    deinit {
        job?.cancel(); ioCancellation?.cancel(); textCapabilityToken?.cancel()
        NotificationCenter.default.removeObserver(self)
        if let canvasEventMonitor { NSEvent.removeMonitor(canvasEventMonitor) }
        if let root { try? FileManager.default.removeItem(at: root) }
        for url in cropCanvasRoots{try? FileManager.default.removeItem(at:url)}
    }
    @objc private func textSelectionChanged(){updateTextSelectionState()}
    @objc private func pageChanged() {
        guard tracksCanvasPageChanges else { return }
        if let page = pdfView.currentPage, let document {
            let index=document.index(for:page)
            // PDFKit can repeat the current-page notification during layout or
            // accessibility queries. Publishing an unchanged value re-enters
            // SwiftUI layout; actual scrolling is observed by the canvas host.
            guard pages.indices.contains(index),currentPage != index+1 else {return}
            currentPage=index+1
            drawingController?.refreshOverlay()
        }
    }
    @objc private func scaleChanged() {
        // Native resize/pinch notifications can arrive during SwiftUI layout.
        // Coalesce onto the next main turn and always read the latest factor.
        guard !scaleRefreshScheduled else { return }
        scaleRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scaleRefreshScheduled = false; self.refreshZoomState()
        }
    }
    func refreshZoomState() {
        drawingController?.refreshOverlay()
        let scale = pdfView.scaleFactor
        if scale.isFinite, scale > 0, scale != zoomScale { zoomScale = scale }
        if isFitToWindow != pdfView.autoScales { isFitToWindow = pdfView.autoScales }
    }
    var zoomLabel: String {
        guard document != nil, zoomScale.isFinite, zoomScale > 0, zoomScale < 100_000 else { return "—" }
        return "\(Int((zoomScale * 100).rounded()))%"
    }
    var zoomDescription: String { document == nil ? "Open a PDF to zoom" : "\(zoomLabel) · \(isFitToWindow ? "Fit Width (Auto)" : "Manual zoom")" }
    var canZoomIn: Bool { document != nil && !interactionBlocked && pdfView.canZoomIn }
    var canZoomOut: Bool { document != nil && !interactionBlocked && pdfView.canZoomOut }
    func canSetZoom(percent: Int) -> Bool {
        let factor = CGFloat(percent) / 100
        return document != nil && !interactionBlocked && percent > 0 && factor >= pdfView.minScaleFactor && factor <= pdfView.maxScaleFactor
    }
    func zoomIn() {
        guard canZoomIn else { return }
        pdfView.autoScales = false; pdfView.zoomIn(nil); refreshZoomState()
    }
    func zoomOut() {
        guard canZoomOut else { return }
        pdfView.autoScales = false; pdfView.zoomOut(nil); refreshZoomState()
    }
    func setZoom(percent: Int) {
        guard canSetZoom(percent: percent) else { return }
        pdfView.autoScales = false; pdfView.scaleFactor = CGFloat(percent) / 100; refreshZoomState()
    }
    func fitWidth() {
        guard document != nil, !interactionBlocked else { return }
        // In singlePageContinuous mode PDFKit autoScales means fit width.
        // No document detach/reinstall or page mutation is needed.
        pdfView.autoScales = true; pdfView.layoutDocumentView(); refreshZoomState()
    }
    func canNavigatePage(forward: Bool) -> Bool {
        document != nil && !interactionBlocked && pages.indices.contains(currentPage - 1) && pages.indices.contains(currentPage - 1 + (forward ? 1 : -1))
    }
    var pagePositionLabel: String { document == nil ? "No document" : "Page \(currentPage) of \(pages.count)" }
    private func updateDirtyState() {
        isDirty = recoveredUnsaved || pages != savedPages
        if let window=documentWindow {
            let title=document == nil ? "SecurePDF":name
            if window.title != title {window.title=title}
            NativeDocumentTabs.update(window,session:self)
        }
    }
    func openPanel() {
        guard !interactionBlocked, let window = documentWindow ?? NSApp.keyWindow else { return }
        // A SwiftUI sheet may still be animating out after its binding clears.
        // Never attach a file panel behind that closing sheet.
        guard window.attachedSheet == nil else {
            message = "Wait for the current dialog to close, then choose Open again."
            return
        }
        let panel = NativePanels.pdfOpen(multiple:true)
        transitionPending = true
        panel.beginSheetModal(for: window) { response in
            self.transitionPending = false
            if response == .OK {self.openDocuments(panel.urls)}
        }
    }
    func openDocuments(_ urls:[URL]) {
        guard let first=urls.first else{return}
        if urls.count>1, let tabLifecycle,let window=documentWindow {
            let reuse=document==nil && !interactionBlocked
            if reuse {open(first)}
            tabLifecycle.enqueueBatch(Array(urls.dropFirst(reuse ? 1:0)),parent:window)
            return
        }
        open(first)
        for url in urls.dropFirst(){openInNewWindow?(url)}
    }
    func open(_ url: URL) {
        if let openInNewWindow, document != nil || interactionBlocked {
            openInNewWindow(url)
            return
        }
        guard !interactionBlocked else { message = "Finish or cancel the current operation before opening another PDF."; return }
        if let tabLifecycle, let window = documentWindow, document == nil {
            transitionPending = true
            Task {
                let cost = await DocumentResourcePolicy.openingCost(url)
                transitionPending = false
                guard tabLifecycle.sessions[ObjectIdentifier(window)] === self, document == nil,
                      !interactionBlocked, tabLifecycle.admitDocument(incoming:cost) else { return }
                tabLifecycle.openAdmittedDocument(self,url:url,window:window,reservation:cost)
            }
            return
        }
        Task {
            guard await prepareToLeave() else { return }
            await openPasswordFlow(url)
        }
    }
    // Tests and the guarded Open flow share the same actual loader.
    func loadDocument(at url: URL,password:String?=nil,requireOwner:Bool=false) async throws {
        try await loadDocument(at: url, password: password, requireOwner: requireOwner, recovery: nil)
    }
    private func loadDocument(at url: URL, password: String?, requireOwner: Bool,
                              recovery: (RecoveryLease, DraftMetadata, DraftVersion, Bool)?) async throws {
        guard !busy else { throw DocumentError.io("Opening while another operation is running") }
        busy = true; jobTitle = "Opening PDF"; progress = 0
        let cancellation = WorkCancellation(); ioCancellation = cancellation
        let access = url.startAccessingSecurityScopedResource()
        defer {
            if access { url.stopAccessingSecurityScopedResource() }
            ioCancellation = nil; busy = false
        }
        let prepared = try await withTaskCancellationHandler(operation: {
            try await Task.detached {
                try DocumentLoader.load(url, cancellation: cancellation,password:password,requireOwner:requireOwner,resources:self.engineResources,recoveryVersion: recovery?.2) { value in
                    Task { @MainActor in self.progress = value }
                }
            }.value
        }, onCancel: { cancellation.cancel() })
        do { try cancellation.check() }
        catch { try? FileManager.default.removeItem(at: prepared.root); throw error }
        var logicalIndex:LogicalTextIndex?
        var indexFailure:String?
        if OfficeTextCompatibility.applies(prepared.document){
            jobTitle="Preparing offline Hindi text search"
            do{
                let snapshot=prepared.root.appendingPathComponent("input.pdf"),resources=engineResources
                logicalIndex=try await withTaskCancellationHandler(operation:{try await Task.detached{try OfficeTextCompatibility.index(snapshot,resources:resources,cancellation:cancellation){value in Task{@MainActor in self.progress=value}}}.value},onCancel:{cancellation.cancel()})
            }catch is CancellationError{try? FileManager.default.removeItem(at:prepared.root);throw CancellationError()}
            catch{indexFailure=error.localizedDescription}
        }
        do{try cancellation.check()}catch{try? FileManager.default.removeItem(at:prepared.root);throw error}
        let incomingReview=outputReviewContext.flatMap {$0.url.standardizedFileURL==url.standardizedFileURL ? $0:nil}
        closeDocumentNow()
        outputReviewContext=incomingReview
        recoveredProtections=incomingReview?.protectedSources ?? []
        sourceSecurity=prepared.security
        logicalTextIndexes=logicalIndex.map{[Self.baseTextID:$0]} ?? [:]
        logicalTextFailure=indexFailure
        structuralIssue = prepared.structuralIssue
        root = prepared.root; sourceReference = recovery?.1.sources.first ?? prepared.source
        if let (lease, metadata, _, latest) = recovery {
            // Opening a previous revision forks it. Save/Discard must not delete newer work.
            draft = latest ? lease : nil
            recoveredUnsaved = true
            recoveredProtections = Array(metadata.sources.dropFirst())
            recoveryStatus = "Recovered draft"
        }
        sourceSnapshot = prepared.root.appendingPathComponent("input.pdf")
        documentID = UUID(); document = prepared.document; document?.delegate = self
        pages = prepared.pages; originalPages = pages; savedPages = pages
        pageStorage = Dictionary(uniqueKeysWithValues: pages.enumerated().compactMap { index, state in
            prepared.document.page(at: index).map { (state.id, $0) }
        })
        pageOwners = Dictionary(uniqueKeysWithValues: pages.map { ($0.id,prepared.document) })
        pdfView.permitsCopy=prepared.security?.owner == true || prepared.security?.permissions["extract"] != false
        name = recovery?.1.name ?? url.lastPathComponent; revision = 0; currentPage = 1
        pdfView.document = document
        if recovery == nil { recents.add(url) }; refreshZoomState(); updateDirtyState()
        message = logicalTextFailure.map{"PDF opened for viewing · "+$0} ?? "Original protected · Editing a working copy"
    }
    func previewDraft(_ choice: DraftChoice) async throws -> DraftPreview {
        guard let store = draftStore else { throw DraftFailure.changed }
        let token = WorkCancellation()
        return try await withTaskCancellationHandler {
            try await Task.detached { try store.preview(choice, token: token) }.value
        } onCancel: { token.cancel() }
    }

    func openRecovery(_ choice: DraftChoice) throws {
        guard let store = draftStore, let lease = store.claim(choice.record.id) else { throw DraftFailure.changed }
        let url = try lease.file(for: choice)
        _ = try lease.read().locating(choice.original)
        recoveryPresented = false
        if document != nil, let router = tabLifecycle, let window = documentWindow {
            guard let id = router.queueOpen(url, relativeTo: window) else { return }
            router.pendingOpens[id]?.recovery = choice
            router.presentQueued(id)
        } else {
            Task {
                do { try await recover(choice.record.id, choice: choice) }
                catch { presentOperationError(error) }
            }
        }
    }

    func recover(_ id: UUID, choice: DraftChoice? = nil) async throws {
        guard !interactionBlocked, let lease = draftStore?.claim(id) else { throw DraftFailure.changed }
        let record = try lease.record(id)
        let selected = choice ?? DraftChoice(record: record, version: record.versions[0])
        guard selected.record.id == id else { throw DraftFailure.changed }
        let url = try lease.file(for: selected)
        let metadata = try record.metadata.locating(selected.original)
        guard await prepareToLeave() else { return }
        let latest = selected.version == record.versions.first
        try await loadDocument(at: url, password: nil, requireOwner: false,
                               recovery: (lease, metadata, selected.version, latest))
        if let number = selected.version.page, (1...pages.count).contains(number) {
            goToPage(id: pages[number - 1].id)
        }
        message = !latest ? "Earlier copy opened. Newer drafts are still available."
            : metadata.originalAvailable ? "Recovered unsaved edits. Save a copy to keep them."
            : "Original unavailable. Save a new copy to keep the recovered edits."
    }

    func retryRecovery() {
        guard recoveryRetryAvailable, isDirty, !interactionBlocked else { return }
        checkpointDraft()
    }

    func waitForDraftCheckpoint() async { await draftTask?.value }

    private func clearDraft() {
        recoveryRetryAvailable = false
        writingDraft?.cancel()
        draftToken?.cancel()
        draftToken = nil
        draft?.discard()
        draft = nil
        recoveryStatus = ""
    }

    private func checkpointDraft() {
        guard recoveryEnabled else { return }
        recoveryRetryAvailable = false
        guard isDirty else { clearDraft(); return }
        guard let draftStore else {
            recoveryStatus = "Recovery storage unavailable. Use Save As."
            return
        }
        guard !requiresProtectedPageOutput, !prefersProtectedExport else {
            clearDraft()
            recoveryStatus = "Recovery unavailable for protected PDFs. Save a protected copy."
            return
        }
        let previous = draftTask
        // Coalesce waiting revisions. Let the writer make progress even during
        // continuous edits. Clear/save/close still cancel both tokens.
        if draftToken !== writingDraft { draftToken?.cancel() }
        let token = WorkCancellation()
        draftToken = token
        do {
            let request = try workingExportRequest()
            let lease = try draft ?? draftStore.createDraft()
            draft = lease
            let originals = [request.source] + request.sources.values.compactMap(\.original) + request.protectedInputs
            let metadata = DraftMetadata(name: name, sources: originals)
            let position = currentPage
            recoveryStatus = "Saving recovery draft…"
            draftTask = Task { [weak self] in
                await previous?.value
                guard self?.draftToken === token else { return }
                self?.writingDraft = token
                defer { self?.writingDraft = nil }
                do {
                    try await Task.detached {
                        try token.check()
                        try lease.checkpoint(request, metadata: metadata, token: token, page: position)
                    }.value
                    if self?.draftToken === token { self?.recoveryStatus = "Recovery draft saved" }
                } catch {
                    if self?.draftToken === token {
                        self?.recoveryRetryAvailable = true
                        self?.recoveryStatus = (error as? DraftFailure)?.errorDescription ?? "Latest edits have no recovery copy. Save a copy or retry."
                    }
                }
            }
        } catch {
            recoveryRetryAvailable = true
            recoveryStatus = "Recovery storage unavailable. Use Save As."
        }
    }

    func closeDocumentNow() {
        outputReviewTask?.cancel();outputReviewTask=nil;latestPDFOutput=nil;outputReviewContext=nil
        presentationController?.exit()
        dismissOperationGuidance(); textSupportPresented = false
        clearDraft()
        stopExistingTextMode()
        existingTextDraft = nil
        contentDocuments = [:]
        recoveredUnsaved = false
        recoveredProtections = []

        logicalSearchTask?.cancel();logicalSearchToken?.cancel();logicalSearchToken=nil;logicalSearchTask=nil;logicalTextIndexes=[:];logicalTextFailure=nil;searchEpoch=UUID()
        drawingController?.cancelGesture(); noteEditor=nil; decorationEditor=nil; cropEditor=nil; placementEditor=nil; placementSources=[]; placementImportedBytes=0; hasTextSelection=false; selectedDrawing=nil; drawingTool = .read
        pageDrag = nil
        navigationEpoch &+= 1; tracksCanvasPageChanges = true
        if document != nil { Task { await ThumbnailRenderer.shared.clearCache() } }
        document?.cancelFindString(); pdfView.document = nil; document = nil
        editUndoManager.removeAllActions(); history = EditHistory()
        structuralIssue = nil
        selectedPageIDs = []; selectionAnchor = nil; rangeInput = ""; rangeError = nil; pageStorage = [:]; pageOwners = [:]; importedSources = [:]
        pages = []; originalPages = []; savedPages = []; documentID = nil; revision = 0
        sourceSecurity=nil;prefersProtectedExport=false;pdfView.permitsCopy=true
        sourceReference = nil; sourceSnapshot = nil; report = nil; matches = []; searchQuery = ""
        currentPage = 1; name = "SecurePDF"
        if let root { try? FileManager.default.removeItem(at: root) }
        let obsoleteCanvases=cropCanvasRoots;cropCanvasRoots=[]
        Task.detached{for url in obsoleteCanvases{try? FileManager.default.removeItem(at:url)}}
        root = nil; refreshZoomState(); updateDirtyState()
    }
    func requestClose() {
        guard !interactionBlocked else { message = "Finish or cancel the current operation before closing."; return }
        Task { if await prepareToLeave() { closeDocumentNow(); message = "Document closed. Offline workspace ready." } }
    }
    func resolveUnsavedChanges(decide: () async -> UnsavedChoice, save: () async -> Bool) async -> Bool {
        guard isDirty else { return true }
        switch await decide() {
        case .cancel: return false
        case .discard: return true // discard only when the actual transition succeeds
        case .save: return await save() && !isDirty
        }
    }
    func prepareToLeave() async -> Bool {
        guard !interactionBlocked else { message = "Finish or cancel the current operation, then try again."; return false }
        transitionPending = true
        defer { transitionPending = false }
        return await resolveUnsavedChanges(decide: {
            guard let window = self.documentWindow ?? NSApp.keyWindow else { return .cancel }
            let alert = NSAlert(); alert.alertStyle = .warning
            alert.messageText = "Save changes to \(self.name)?"
            alert.informativeText = "Your edits have not been exported. Save As preserves the original PDF."
            alert.addButton(withTitle: "Save As…"); alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Discard Changes")
            return await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { response in
                    continuation.resume(returning: response == .alertFirstButtonReturn ? .save : response == .alertThirdButtonReturn ? .discard : .cancel)
                }
            }
        }, save: { await self.saveDocument() })
    }
    func snapshot(for page: PageState) -> URL? {
        if let id=page.effectiveSourceID {return importedSources[id]?.snapshot}
        return sourceSnapshot
    }
    func requireStructuralSupport() throws {
        if let structuralIssue { throw DocumentError.preservation(structuralIssue) }
        guard document != nil else { throw DocumentError.invalidCommand }
    }
    var currentPageID: UUID? { pages.indices.contains(currentPage - 1) ? pages[currentPage - 1].id : nil }
    var selectedPositions: [Int] { pages.enumerated().compactMap { selectedPageIDs.contains($0.element.id) ? $0.offset + 1 : nil } }
    var canUseSelection: Bool { !editingBlocked && !selectedPageIDs.isEmpty && document != nil }
    func selectAllPages() { guard !interactionBlocked else { return }; selectedPageIDs = Set(pages.map(\.id)) }
    func selectPageParity(odd: Bool) {
        guard !interactionBlocked else { return }
        selectedPageIDs = Set(pages.enumerated().compactMap { index, page in
            (index.isMultiple(of: 2) == odd) ? page.id : nil
        })
        selectionAnchor = nil
    }

    func invertPageSelection() {
        guard !interactionBlocked else { return }
        selectedPageIDs = Set(pages.map(\.id)).subtracting(selectedPageIDs)
        selectionAnchor = nil
    }
    func clearSelection() { guard !interactionBlocked else { return }; selectedPageIDs = []; selectionAnchor = nil }
    func applyRange() {
        guard !interactionBlocked else { return }
        do {
            let positions = try PageRanges.parse(rangeInput.replacingOccurrences(of: "–", with: "-"), count: pages.count)
            selectedPageIDs = Set(positions.map { pages[$0 - 1].id }); rangeError = nil
            selectionAnchor = positions.first.map { pages[$0 - 1].id }
        } catch { rangeError = error.localizedDescription }
    }
    func selectPage(_ id: UUID, toggle: Bool = false, extend: Bool = false, navigate: Bool = true) {
        guard !interactionBlocked, let index = pages.firstIndex(where: { $0.id == id }) else { return }
        if extend, let anchor = selectionAnchor, let start = pages.firstIndex(where: { $0.id == anchor }) {
            let range = Set(pages[min(start,index)...max(start,index)].map(\.id))
            selectedPageIDs = toggle ? selectedPageIDs.union(range) : range
        } else if toggle {
            if !selectedPageIDs.insert(id).inserted { selectedPageIDs.remove(id) }
            selectionAnchor = id
        } else { selectedPageIDs = [id]; selectionAnchor = id }
        if navigate { goToPage(id: id) }
    }
    func applyDecoration(_ draft:DecorationDraft,ids:Set<UUID>,input:DecorationInput)async throws{
        guard !busy,decorationEditor?.id==draft.id,documentID==draft.documentID,revision==draft.revision else{throw DocumentError.destinationChanged}
        let token=WorkCancellation();busy=true;ioCancellation=token;jobTitle=(input.remove ? "Removing ":"Preparing ")+draft.kind.title;progress=0
        defer{busy=false;ioCancellation=nil}
        let prepared=try await withTaskCancellationHandler(operation:{try await Task.detached{
            try PageDecoration.prepare(draft,ids:ids,input:input,cancellation:token){value in Task{@MainActor in if self.ioCancellation === token{self.progress=value}}}
        }.value},onCancel:{token.cancel()})
        try token.check()
        guard decorationEditor?.id==draft.id,documentID==draft.documentID,revision==draft.revision else{throw DocumentError.destinationChanged}
        guard placementImportedBytes+prepared.importedBytes<=32*1024*1024 else{throw PageDecoration.error("Imported-image history exceeds 32 MiB. Save As and reopen before importing more images.")}
        busy=false;ioCancellation=nil;decorationEditor=nil
        do{try recordEdit((input.remove ? "Remove ":"Apply ")+draft.kind.title,after:prepared.pages)}catch{decorationEditor=draft;throw error}
        if let source=prepared.original{placementSources.append(source);placementImportedBytes+=prepared.importedBytes}
        progress=1
    }
    func applyCrop(_ draft:CropDraft,ids:Set<UUID>,region:CropRegion,reset:Bool)async throws{
        guard !busy,cropEditor?.id==draft.id,documentID==draft.documentID,revision==draft.revision else{throw DocumentError.preservation("The document changed. Cancel and open Crop Pages again.")}
        let token=WorkCancellation();busy=true;ioCancellation=token;jobTitle=reset ? "Resetting page crops":"Cropping pages";progress=0
        defer{busy=false;ioCancellation=nil}
        let needsExpandedCanvas=reset && pages.enumerated().contains{index,state in
            guard ids.contains(state.id),let ref=document?.page(at:index)?.pageRef else{return false}
            return !ExportValidation.sameRectangle(ref.getBoxRect(.cropBox),ref.getBoxRect(.mediaBox))
        }
        let next=try await withTaskCancellationHandler(operation:{try await Task.detached{
            try CropOperation.prepare(draft.request,ids:ids,region:region,reset:reset,cancellation:token){value in Task{@MainActor in if self.ioCancellation === token{self.progress=max(self.progress,value*0.95)}}}
        }.value},onCancel:{token.cancel()})
        let expanded:PreparedCropCanvas?
        if needsExpandedCanvas{
            jobTitle="Restoring full-page text and visible bounds"
            expanded=try await withTaskCancellationHandler(operation:{try await Task.detached{try CropOperation.expandedCanvas(draft.request,cancellation:token){value in Task{@MainActor in if self.ioCancellation === token{self.progress=value}}}}.value},onCancel:{token.cancel()})
        }else{expanded=nil}
        var adopted=false
        defer{if let expanded,!adopted{try? FileManager.default.removeItem(at:expanded.root)}}
        try token.check();guard cropEditor?.id==draft.id,documentID==draft.documentID,revision==draft.revision else{throw DocumentError.preservation("The document changed. No crop was applied; cancel and try again.")}
        busy=false;ioCancellation=nil;cropEditor=nil
        do{try recordEdit(reset ? "Reset Page Crop":"Crop Pages",after:next)}catch{cropEditor=draft;throw error}
        if let expanded{
            let scale=pdfView.scaleFactor,auto=pdfView.autoScales,current=currentPageID
            document?.cancelFindString();pdfView.document=nil
            document=expanded.document;document?.delegate=self
            for (i,state) in pages.enumerated(){
                guard let page=expanded.document.page(at:i) else{continue}
                pageStorage[state.id]=page;pageOwners[state.id]=expanded.document
                if let crop=state.crop ?? state.originalCrop{page.setBounds(crop.rect,for:.cropBox)}
                page.rotation=state.rotation;PreservationPolicy.protectCanvas(page)
            }
            cropCanvasRoots.append(expanded.root);adopted=true
            pdfView.document=document
            if auto{pdfView.autoScales=true}else{pdfView.scaleFactor=scale}
            pdfView.layoutDocumentView();if let current{goToPage(id:current);restoreNavigationAfterLayout(id:current)}
            drawingController?.refreshOverlay()
        }
        progress=1
    }
    func preparePlacement(_ request:PlacementRequest)async throws{
        guard let draft=placementEditor,draft.id==request.draftID,documentID==draft.documentID,revision==draft.revision,!busy else{throw DocumentError.destinationChanged}
        let token=WorkCancellation();busy=true;ioCancellation=token;jobTitle="Preparing \(draft.kind.title)";progress=0.1
        defer{busy=false;ioCancellation=nil}
        let prepared=try await withTaskCancellationHandler(operation:{
            try await Task.detached{try PlacementAppearance.prepare(request,draft:draft,cancellation:token)}.value
        },onCancel:{token.cancel()})
        try token.check()
        let importedBytes=request.imageURL == nil ? 0:(prepared.model.placement?.png?.count ?? 0)
        guard placementImportedBytes+importedBytes<=32*1024*1024 else{throw DocumentError.preservation("This session reached its 32 MiB imported-image history budget. Save As, close and reopen the saved copy before importing more images; existing edits remain intact.")}
        guard placementEditor?.id==draft.id,documentID==draft.documentID,revision==draft.revision else{throw DocumentError.destinationChanged}
        busy=false;ioCancellation=nil;placementEditor=nil
        do{try commitDrawing(prepared.model,pageID:draft.pageID,title:draft.original==nil ? "Add \(draft.kind.title)":"Edit \(draft.kind.title)")}
        catch{placementEditor=draft;throw error}
        if let original=prepared.originalInput{placementSources.append(original);placementImportedBytes+=importedBytes}
        drawingTool = .select;progress=1;message="\(draft.kind.title) added/updated · Drag to move; corner handles resize · Source preserved"
    }
    func prepareTextMarkup(_ kind:DrawingAnnotation.DrawingKind)async throws{
        let edit=try textMarkupEdit(kind),expectedID=documentID,expectedRevision=revision
        let ids=Set(edit.targets.map(\.annotationID)),models=edit.pages.flatMap(\.drawings).filter{ids.contains($0.id)}
        let token=WorkCancellation();busy=true;ioCancellation=token;jobTitle="Preparing \(kind.title)";progress=0
        defer{busy=false;ioCancellation=nil}
        try await withTaskCancellationHandler(operation:{
            try await Task.detached{
                for (i,model) in models.enumerated(){
                    try token.check();_ = try TextMarkupAppearance.data(model)
                    Task{@MainActor in if self.busy && self.ioCancellation === token && self.documentID==expectedID && self.revision==expectedRevision{self.progress=max(self.progress,Double(i+1)/Double(max(1,models.count))*0.9)}}
                }
            }.value
        },onCancel:{token.cancel()})
        try token.check()
        guard documentID==expectedID,revision==expectedRevision else{throw DocumentError.destinationChanged}
        busy=false;ioCancellation=nil;try commitTextMarkup(edit,kind:kind);progress=1
    }
    func rotatePage(id: UUID, degrees: Int = 90) throws {
        try rotatePages([id], degrees: degrees)
    }
    func rotatePages(_ ids: Set<UUID>, degrees: Int) throws {
        guard !interactionBlocked, !ids.isEmpty, ids.isSubset(of: Set(pages.map(\.id))), degrees % 90 == 0 else { throw DocumentError.invalidCommand }
        var next = pages
        for i in next.indices where ids.contains(next[i].id) { next[i].rotation = ((next[i].rotation + degrees % 360) % 360 + 360) % 360 }
        try recordEdit("Rotate Pages", after: next)
    }
    func rotateSelected(_ direction: PageRotationDirection) {
        do { try rotatePages(selectedPageIDs, degrees: direction.degrees) } catch { presentOperationError(error) }
    }
    func rotateValidationPage() { rotateCurrentPage(.clockwise) }
    func goToPage(id: UUID) {
        guard let index = pages.firstIndex(where: { $0.id == id }), let page = document?.page(at: index) else { return }
        navigationEpoch &+= 1; tracksCanvasPageChanges = false
        pdfView.go(to: page)
        currentPage = index + 1
    }
    func rotateCurrentPage(_ direction: PageRotationDirection) {
        guard canRotateCurrentPage, let id = currentPageID else { return }
        do { try rotatePage(id: id, degrees: direction.degrees) } catch { presentOperationError(error) }
    }
    func canMove(_ ids: Set<UUID>, up: Bool) -> Bool {
        !editingBlocked && PageOrder.moving(pages, selected: ids, up: up) != pages
    }
    func movePages(_ ids: Set<UUID>, up: Bool) {
        guard canMove(ids, up: up) else { return }
        do { try recordEdit(up ? "Move Pages Up" : "Move Pages Down", after: PageOrder.moving(pages, selected: ids, up: up)) }
        catch { presentOperationError(error) }
    }
    func duplicateSelected() { duplicateTargetPages(selectedPageIDs) }
    func duplicateTargetPages(_ ids: Set<UUID>) {
        guard canAct(on: ids) else { return }
        Task { do { try await duplicatePages(ids: ids) } catch { presentOperationError(error) } }
    }
    func duplicatePages(ids requestedIDs: Set<UUID>? = nil) async throws {
        let ids = requestedIDs ?? selectedPageIDs
        guard canAct(on: ids), let source = sourceReference, let snapshot = sourceSnapshot else { throw DocumentError.invalidCommand }
        try requireStructuralSupport()
        guard pages.count + ids.count <= 1000 else { throw DocumentError.invalidPDF }
        let selected = pages.filter { ids.contains($0.id) }
        let copies = selected.map { PageState(id: UUID(), sourceIndex: $0.sourceIndex, rotation: $0.rotation, label: $0.label, sourceID:$0.sourceID, contentID:$0.contentID, drawings:$0.drawings.map{ var d=$0; d.id=UUID(); return d },originalCrop:$0.originalCrop,crop:$0.crop) }
        let request = ExportRequest(source: source, snapshot: snapshot, pages: copies, modified: true, sources:importedSources,protectedInputs:placementSources+recoveredProtections,engineResources:engineResources)
        let expectedID = documentID, expectedRevision = revision
        let token = WorkCancellation(); busy = true; ioCancellation = token; jobTitle = "Duplicating \(ids.count) \(ids.count == 1 ? "page" : "pages")"; progress = 0
        defer { busy = false; ioCancellation = nil }
        let prepared = try await withTaskCancellationHandler(operation: {
            try await Task.detached {
                TransferredPDF(document: try ExportCoordinator.build(request, cancellation: token) { value in
                    Task { @MainActor in self.progress = value }
                })
            }.value
        }, onCancel: { token.cancel() })
        try token.check()
        guard documentID == expectedID, revision == expectedRevision else { throw DocumentError.destinationChanged }
        var additions: [UUID: PageState] = [:]
        for (i, original) in selected.enumerated() {
            guard let page = prepared.document.page(at: i) else { throw DocumentError.invalidPDF }
            PreservationPolicy.protectCanvas(page)
            pageStorage[copies[i].id] = page; pageOwners[copies[i].id] = prepared.document; additions[original.id] = copies[i]
        }
        var next: [PageState] = []
        for state in pages { next.append(state); if let copy = additions[state.id] { next.append(copy) } }
        busy = false
        try recordEdit("Duplicate Pages", after: next, selection: Set(copies.map(\.id)))
    }
    func recordEdit(_ title: String, after: [PageState], selection: Set<UUID>? = nil) throws {
        if sourceSecurity?.restricted == true{throw PDFSecurityError.ownerRequired}
        guard after.reduce(0,{$0+$1.drawings.reduce(0,{$0+($1.placement?.png?.count ?? 0)})})<=16*1024*1024,after.reduce(0,{$0+$1.drawings.reduce(0,{$0+($1.placement?.decodedPixels ?? 0)})})<=16*1024*1024 else{throw DocumentError.preservation("Image placements exceed the 16 MiB / 16 megapixel document budget. Use smaller images or remove unused placements.")}

        guard after.allSatisfy({$0.drawings.count<=1000}),after.reduce(0,{$0+$1.drawings.count})<=10000,after.reduce(0,{$0+$1.drawings.reduce(0,{$0+$1.pointBudget})})<=200000 else{
            throw DocumentError.preservation("Drawing limit reached (1,000 per page / 10,000 per document / 200,000 path points). Delete drawings or use shorter strokes; the operation was not applied.")
        }
        guard !interactionBlocked, !after.isEmpty, after.count <= 1000, after.reduce(0,{$0+$1.drawings.count})<=10000, after.reduce(0,{$0+$1.drawings.reduce(0,{$0+$1.pointBudget})})<=200000,
              Set(after.map(\.id)).count == after.count,
              after.allSatisfy({ $0.drawings.count<=1000 && Set($0.drawings.map(\.id)).count==$0.drawings.count && $0.drawings.allSatisfy(\.valid) && ($0.crop?.valid ?? true) && pageStorage[$0.id] != nil && $0.rotation >= 0 && $0.rotation < 360 && $0.rotation % 90 == 0 }) else { throw DocumentError.invalidCommand }
        guard after != pages else { return }
        let structural = after.map(\.id) != pages.map(\.id)
        if structural { try requireStructuralSupport() }
        let current = currentPageID
        let nextCurrent = after.contains(where: { $0.id == current }) ? current : after[min(max(currentPage - 1, 0), after.count - 1)].id
        let command = PageEditCommand(title: title, before: pages, after: after, selectionBefore: selectedPageIDs,
                                      selectionAfter: (selection ?? selectedPageIDs).intersection(Set(after.map(\.id))), currentBefore: current, currentAfter: nextCurrent)
        history.record(command)
        let retained = history.commands.reduce(into: Set(after.map(\.id))) { ids, command in
            ids.formUnion(command.before.map(\.id)); ids.formUnion(command.after.map(\.id))
        }
        pageStorage = pageStorage.filter { retained.contains($0.key) }
        pageOwners = pageOwners.filter { retained.contains($0.key) }
        let retainedSources = Set(history.commands.flatMap { ($0.before + $0.after).flatMap { [$0.sourceID, $0.contentID].compactMap { $0 } } })
        let obsolete = importedSources.filter { !retainedSources.contains($0.key) }
        importedSources = importedSources.filter { retainedSources.contains($0.key) }
        logicalTextIndexes=logicalTextIndexes.filter{$0.key==Self.baseTextID || retainedSources.contains($0.key)}
        contentDocuments = contentDocuments.filter { $0.key == Self.baseTextID || retainedSources.contains($0.key) }
        let pendingDraft = draftTask
        Task.detached {
            await pendingDraft?.value
            for source in obsolete.values { try? FileManager.default.removeItem(at: source.snapshot) }
        }
        apply(command, undo: false)
        editUndoManager.beginUndoGrouping()
        editUndoManager.registerUndo(withTarget: self) { $0.undoCommand() }
        editUndoManager.setActionName(title); editUndoManager.endUndoGrouping()
    }
    private func apply(_ command: PageEditCommand, undo: Bool) {
        let next = undo ? command.before : command.after
        let target = undo ? command.currentBefore : command.currentAfter
        let scale = pdfView.scaleFactor, auto = pdfView.autoScales
        document?.cancelFindString(); matches = []; report = nil
        pdfView.clearSelection()
        let changesOrder = next.map(\.id) != pages.map(\.id)
        let previous = Dictionary(uniqueKeysWithValues: pages.map { ($0.id, $0) })
        let changesContent = next.contains { state in
            guard let old = previous[state.id] else { return false }
            return old.contentID != state.contentID
        }
        if changesOrder || changesContent {
            pdfView.document = nil
            let replacement = PDFDocument(); replacement.documentAttributes = document?.documentAttributes
            for (i, state) in next.enumerated() {
                let canonical = contentDocuments[state.effectiveSourceID ?? Self.baseTextID]?.page(at: state.sourceIndex)
                guard let source = canonical ?? pageStorage[state.id], let copy = source.copy() as? PDFPage else { return }
                try? DrawingCodec.apply(state.drawings, to: copy)
                PreservationPolicy.protectCanvas(copy)
                if let crop = state.crop ?? state.originalCrop { copy.setBounds(crop.rect, for: .cropBox) }
                copy.rotation = state.rotation
                replacement.insert(copy, at: i)
                pageStorage[state.id] = copy; pageOwners[state.id] = replacement
            }
            if next.contains(where: { $0.contentID.flatMap { logicalTextIndexes[$0] } != nil }) {
                var attributes = replacement.documentAttributes ?? [:]
                let producer = attributes[PDFDocumentAttribute.producerAttribute] as? String ?? ""
                if !producer.contains("SecurePDF Positioned Text") {
                    attributes[PDFDocumentAttribute.producerAttribute] = producer + "; SecurePDF Positioned Text"
                }
                replacement.documentAttributes = attributes
            }
            document = replacement; document?.delegate = self
        } else {
            // PDFView's render/AX work outlives a setter call. Reinstalling the
            // same live PDFDocument on every rotation restarts that lifecycle
            // unnecessarily (and queues delayed AX page-change callbacks).
            // PDFKit's public contract is to relayout after changing rotation.
            for (i, state) in next.enumerated() where state.rotation != pages[i].rotation {
                document?.page(at: i)?.rotation = state.rotation
            }
        }
        for (i,state) in next.enumerated() where !changesOrder && state.crop != pages[i].crop{
            if let crop=state.crop ?? state.originalCrop{document?.page(at:i)?.setBounds(crop.rect,for:.cropBox)}
        }
        for (i,state) in next.enumerated() where !changesOrder && state.drawings != pages[i].drawings {
            if let page=document?.page(at:i){
                try? DrawingCodec.synchronize(from:pages[i].drawings,to:state.drawings,on:page)
                PreservationPolicy.protectCanvas(page)
                // PDFView caches annotation appearances separately from the
                // page image. A normal needsDisplay leaves old stamp pixels
                // behind after move/delete/Undo. Invalidate via its public API
                // without reinstalling the live document or changing page IDs.
                pdfView.annotationsChanged(on:page)
            }
        }
        pages = next
        if let target=selectedDrawing,!pages.contains(where:{$0.id==target.pageID && $0.drawings.contains(where:{$0.id==target.annotationID})}){selectedDrawing=nil}
        drawingController?.refreshOverlay()
        pdfView.needsDisplay=true
        pdfView.documentView?.needsDisplay=true
        selectedPageIDs = (undo ? command.selectionBefore : command.selectionAfter).intersection(Set(pages.map(\.id)))
        if !pages.contains(where: { $0.id == selectionAnchor }) { selectionAnchor = nil }
        // Position text is a draft tied to the old revision. Never silently apply it to a new order.
        if !rangeInput.isEmpty { rangeInput = ""; rangeError = "Document changed. Enter a range for the new page positions." }
        revision &+= 1
        if changesOrder || changesContent { pdfView.document = document }
        if auto { pdfView.autoScales = true } else { pdfView.scaleFactor = scale }
        pdfView.layoutDocumentView()
        if let target {
            goToPage(id: target)
            restoreNavigationAfterLayout(id: target)
        }
        updateDirtyState()
        checkpointDraft()
        message = "\(undo ? "Undid" : "Applied") \(command.title) · Revision \(revision) · Source preserved"
        // Search results must be explicitly refreshed; automatically restarting
        // search would navigate away from the stable current page after a move.
        if !searchQuery.isEmpty { message += " · Search results cleared; press Return to search again." }
        searchQuery = ""
    }
    func copyEditedLogicalSelection() -> String? {
        guard let selection = pdfView.currentSelection, selection.pages.count == 1,
              let page = selection.pages.first, let document else { return nil }
        let index = document.index(for: page)
        guard pages.indices.contains(index), let source = logicalTextIndexes[pages[index].effectiveSourceID ?? Self.baseTextID],
              source.pages.indices.contains(pages[index].sourceIndex) else { return nil }
        let bounds = selection.bounds(for: page)
        for run in source.pages[pages[index].sourceIndex].runs {
            guard let words = run.words, !run.text.unicodeScalars.allSatisfy(\.isASCII) else { continue }
            let selected = words.filter {
                let overlap = bounds.intersection($0.rect)
                return !overlap.isNull && overlap.width >= $0.width * 0.7 && overlap.height > $0.height * 0.3
            }
            if let first = selected.first, let last = selected.last {
                return (run.text as NSString).substring(with: NSRange(location: first.start, length: last.start + last.length - first.start))
            }
        }
        return nil
    }

    func beginExistingText() {
        let capability = textEditingCapability
        guard capability.canStart else {
            if let issue = capability.issue { presentOperationError(issue) }
            else { message = capability.explanation }
            return
        }
        setWorkspaceMode(.annotate)
        drawingTool = .read
        drawingController?.cancelGesture()
        existingTextClickMode = true
        message = "Edit Existing Text · Click a word or number to edit its text block. Escape exits."
        textEditController?.refreshOverlay()
        // Preserve the keyboard/Find-selection route as well as pointer entry.
        if let selection = pdfView.currentSelection { inspectExistingTextClick(selection) }
    }

    func prepareExistingText(_ selection: PDFSelection) async throws {
        guard let document, selection.pages.count == 1, let page = selection.pages.first,
              let text = selection.string, selection.selectionsByLine().count == 1 else {
            throw DocumentError.preservation("Select one complete horizontal line on a single page.")
        }
        let bounds = selection.bounds(for: page)
        try await prepareExistingText(ExistingTextPlan(page: document.index(for: page), text: text,
                                                       bounds: [bounds.minX, bounds.minY, bounds.width, bounds.height]))
    }

    func prepareExistingText(at point: CGPoint, on page: PDFPage) async throws {
        guard let document, page.bounds(for: .cropBox).contains(point), page.annotation(at: point) == nil else {
            throw DocumentError.invalidCommand
        }
        // Empty text and zero extent encode a PDF-space pointer target.
        try await prepareExistingText(ExistingTextPlan(page: document.index(for: page), text: "",
                                                       bounds: [point.x, point.y, 0, 0]))
    }

    private func prepareExistingText(_ plan: ExistingTextPlan) async throws {
        guard !interactionBlocked, let documentID, pages.indices.contains(plan.page) else { throw DocumentError.invalidCommand }
        let state = pages[plan.page]
        guard let source = snapshot(for: state) else { throw DocumentError.invalidPDF }
        guard sourceSecurity == nil, !prefersProtectedExport,
              state.sourceID.flatMap({ importedSources[$0]?.requiresProtection }) != true else {
            throw TextEditingGuidance.issue("TEXT_DOCUMENT_PROTECTED")
        }
        guard importedSources.count < 19 else {
            throw TextEditingGuidance.issue("TEXT_SOURCE_LIMIT")
        }
        let sourcePlan = ExistingTextPlan(page: state.sourceIndex, text: plan.text, bounds: plan.bounds)
        let resources = engineResources, expectedRevision = revision, token = WorkCancellation()
        busy = true
        jobTitle = "Identifying the selected PDF text"
        progress = 0
        ioCancellation = token
        defer { busy = false; ioCancellation = nil }
        let target = try await withTaskCancellationHandler(operation: {
            try await Task.detached {
                let directory = try SecureFileAccess.workspace()
                defer { try? FileManager.default.removeItem(at: directory) }
                let target = try ExistingTextWorker.run(sourcePlan, source: source, directory: directory,
                                                       resources: resources, cancellation: token)
                guard let parsed = PDFDocument(url: source) else { throw DocumentError.invalidPDF }
                return TextInspection(target: target, document: parsed)
            }.value
        }, onCancel: { token.cancel() })
        try token.check()
        try validateTargetRevision(documentID: documentID, revision: expectedRevision)
        existingTextDraft = ExistingTextDraft(documentID: documentID, revision: expectedRevision, pageID: state.id,
            displayPage: plan.page + 1, source: source, sourceDocument: target.document, plan: sourcePlan, target: target.target)
    }

    func previewExistingText(_ draft: ExistingTextDraft, replacement: String, shapingFont: String? = nil, centered: Bool = false) async throws -> ExistingTextPreview {
        try validateTargetRevision(documentID: draft.documentID, revision: draft.revision)
        guard existingTextDraft?.id == draft.id else { throw DocumentError.invalidCommand }
        let source = draft.source
        if let reason = draft.target.fitError(replacement) { throw DocumentError.preservation(reason) }
        let resources = engineResources, token = WorkCancellation()
        let retained = [sourceSnapshot].compactMap { $0 } + importedSources.values.map(\.snapshot)
        let result = try await withTaskCancellationHandler(operation: {
            try await Task.detached {
                let bytes = try retained.reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
                let result = try ExistingTextWorker.preview(draft, replacement: replacement, source: source, resources: resources, cancellation: token, shapingFont: shapingFont, centered: centered)
                do {
                    guard try bytes + (result.snapshot.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= AssemblyPolicy.maximumBytes else {
                        throw TextEditingGuidance.issue("TEXT_SOURCE_LIMIT")
                    }
                    return result
                } catch { result.discard(); throw error }
            }.value
        }, onCancel: { token.cancel() })
        do {
            try token.check()
            try validateTargetRevision(documentID: draft.documentID, revision: draft.revision)
            guard existingTextDraft?.id == draft.id else { throw CancellationError() }
            return result
        } catch {
            result.discard()
            throw error
        }
    }

    func applyExistingText(_ draft: ExistingTextDraft, preview: ExistingTextPreview) throws {
        try validateTargetRevision(documentID: draft.documentID, revision: draft.revision)
        guard !busy, existingTextDraft?.id == draft.id, preview.draftID == draft.id,
              let position = pages.firstIndex(where: { $0.id == draft.pageID }),
              snapshot(for: pages[position]) == draft.source,
              preview.document.pageCount == draft.sourceDocument.pageCount else { throw DocumentError.invalidCommand }
        let before = pages[position], contentID = UUID()
        // Preview workspaces/snapshots are immutable and retained by history.
        // No page order, annotation model or source provenance is baked away.
        contentDocuments[before.effectiveSourceID ?? Self.baseTextID] = draft.sourceDocument
        contentDocuments[contentID] = preview.document
        importedSources[contentID] = ImportedSource(snapshot: preview.snapshot, original: nil, isContentVersion: true)
        if let index = preview.logicalIndex { logicalTextIndexes[contentID] = index }
        var next = pages; next[position].contentID = contentID
        existingTextDraft = nil
        do {
            try recordEdit("Edit Existing Text", after: next)
            cropCanvasRoots.append(preview.directory)
        } catch {
            importedSources[contentID] = nil; contentDocuments[contentID] = nil; logicalTextIndexes[contentID] = nil
            existingTextDraft = draft
            throw error
        }
    }

    private func restoreNavigationAfterLayout(id: UUID) {
        let epoch = navigationEpoch, expectedID = documentID, expectedRevision = revision
        // PDFKit schedules document/auto-scale layout after assignment. Resolve
        // the stable ID again after that layout; never replay an old offset.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.documentID == expectedID, self.revision == expectedRevision, self.navigationEpoch == epoch else { return }
            self.pdfView.layoutDocumentView()
            self.goToPage(id: id)
            let secondEpoch = self.navigationEpoch
            DispatchQueue.main.async { [weak self] in
                guard let self, self.documentID == expectedID, self.revision == expectedRevision, self.navigationEpoch == secondEpoch else { return }
                self.goToPage(id: id)
            }
        }
    }
    func navigatePage(forward: Bool) {
        guard canNavigatePage(forward: forward) else { return }
        let index = currentPage - 1 + (forward ? 1 : -1)
        if pages.indices.contains(index) { goToPage(id: pages[index].id) }
    }
    private func undoCommand() {
        guard !busy, let command = history.undo() else { return }
        apply(command, undo: true)
        editUndoManager.registerUndo(withTarget: self) { $0.redoCommand() }
        editUndoManager.setActionName(command.title)
    }
    private func redoCommand() {
        guard !busy, let command = history.redo() else { return }
        apply(command, undo: false)
        editUndoManager.registerUndo(withTarget: self) { $0.undoCommand() }
        editUndoManager.setActionName(command.title)
    }
    func presentOperationError(_ error: Error) {
        if error is CancellationError {
            message = "Operation cancelled before commit. Working pages, source and previous destination are unchanged."
        } else {
            operationGuidance = OperationGuidance.operation(error)
            operationError = operationGuidance?.errorDescription
        }
    }
    func undo() { if canUndo { editUndoManager.undo() } }
    func redo() { if canRedo { editUndoManager.redo() } }
    func search(_ text: String) {
        logicalSearchTask?.cancel();logicalSearchToken?.cancel();searchEpoch=UUID()
        document?.cancelFindString(); matches = []; matchIndex = 0; searchQuery = text
        guard !text.isEmpty else{return}
        let ascii = text.unicodeScalars.allSatisfy(\.isASCII)
        let editedOnly = ascii && document.map(OfficeTextCompatibility.containsPositionedEdits) == true
        if ascii && !editedOnly { document?.beginFindString(text,withOptions:[.caseInsensitive]);return }
        if editedOnly && logicalTextIndexes.isEmpty { document?.beginFindString(text, withOptions: [.caseInsensitive]); return }
        if let failure=logicalTextFailure{operationError=failure;return}
        guard !logicalTextIndexes.isEmpty,let doc=document else{document?.beginFindString(text,withOptions:[.caseInsensitive]);return}
        let indexes=logicalTextIndexes,baseTextID=Self.baseTextID
        let token=WorkCancellation(),epoch=searchEpoch,expectedRevision=revision,states=pages
        logicalSearchToken=token;busy=true;ioCancellation=token;jobTitle="Searching document text";progress=0
        logicalSearchTask=Task{@MainActor in
            defer{if self.ioCancellation === token{self.busy=false;self.ioCancellation=nil};if self.logicalSearchToken === token{self.logicalSearchToken=nil}}
            do{
                let results=try await withTaskCancellationHandler(operation:{try await Task.detached{
                    var all:[LogicalTextMatch]=[]
                    for (id,index) in indexes{all += try OfficeTextCompatibility.matches(index,pages:states,query:text,sourceID:id==baseTextID ? nil:id,cancellation:token,editedOnly:editedOnly)}
                    return Array(all.sorted{$0.position<$1.position}.prefix(1000))
                }.value},onCancel:{token.cancel()})
                try token.check();guard self.document === doc,self.revision==expectedRevision,self.searchEpoch==epoch else{return}
                for result in results{
                    guard let page=doc.page(at:result.position) else{continue}
                    let combined=PDFSelection(document:doc)
                    for box in result.boxes{if let selection=page.selection(for:box.rect){combined.add(selection)}}
                    if !combined.pages.isEmpty{self.matches.append(combined)}
                }
                self.progress=1;if let first=self.matches.first{self.revealSearchMatch(first)}
                doc.beginFindString(text,withOptions:[.caseInsensitive])
            }catch is CancellationError{}catch{self.presentOperationError(error)}
        }
    }
    nonisolated func didMatchString(_ instance: PDFSelection) {
        Task { @MainActor in
            guard let doc = self.document, !self.searchQuery.isEmpty,
                  instance.pages.allSatisfy({ $0.document === doc }),
                  instance.string?.range(of: self.searchQuery, options: .caseInsensitive) != nil,
                  instance.pages.contains(where:{page in
                      let visible=instance.bounds(for:page).intersection(page.bounds(for:.cropBox))
                      return !visible.isNull && visible.width>0 && visible.height>0
                  }) else { return }
            guard self.searchQuery.unicodeScalars.allSatisfy(\.isASCII) || !instance.pages.contains(where:{page in
                let i=doc.index(for:page);guard self.pages.indices.contains(i) else{return true}
                return self.logicalTextIndexes[self.pages[i].effectiveSourceID ?? Self.baseTextID] != nil
            }) else{return}
            if OfficeTextCompatibility.containsPositionedEdits(doc),
               self.matches.contains(where: { previous in
                   instance.pages.contains { page in
                       guard previous.pages.contains(where: { $0 === page }) else { return false }
                       let a = instance.bounds(for: page), b = previous.bounds(for: page)
                       let overlap = a.intersection(b)
                       return !overlap.isNull && overlap.width >= min(a.width, b.width) * 0.8
                           && overlap.height >= min(a.height, b.height) * 0.8
                   }
               }) { return }
            guard self.matches.count < 1000 else { doc.cancelFindString(); return }
            self.matches.append(instance)
            if self.matches.count == 1 { self.revealSearchMatch(instance) }
        }
    }
    private func revealSearchMatch(_ selection: PDFSelection) {
        navigationEpoch &+= 1; tracksCanvasPageChanges = false
        pdfView.setCurrentSelection(selection, animate: true); pdfView.go(to: selection)
        if let page = selection.pages.first, let document { currentPage = document.index(for:page) + 1 }
    }
    func nextMatch() { stepMatch(1) }
    func previousMatch() { stepMatch(-1) }

    private func stepMatch(_ offset: Int) {
        guard !matches.isEmpty, !interactionBlocked else { return }
        matchIndex = (matchIndex + offset + matches.count) % matches.count
        revealSearchMatch(matches[matchIndex])
    }
    func run(_ command: String) {
        guard !interactionBlocked else { return }
        busy = true; jobTitle = "Inspecting immutable source"; progress = 0; report = nil
        job = Task {
            var temporary: URL?
            defer {
                if let temporary { try? FileManager.default.removeItem(at: temporary) }
                busy = false; job = nil
            }
            do {
                let workspace: URL
                if let root { workspace = root } else { workspace = try SecureFileAccess.workspace(); temporary = workspace }
                if command == "inspect_document" {
                    let capabilities = try await PythonEngineClient.execute(command: "capabilities", root: workspace) { _ in }
                    let response = try JSONDecoder().decode(EngineResponse.self, from: capabilities)
                    guard response.result?.commands?.contains(command) == true else { throw EngineError.failed("COMMAND_UNSUPPORTED") }
                }
                let output = try await PythonEngineClient.execute(command: command, root: workspace) { value in
                    Task { @MainActor in self.progress = value }
                }
                if command == "health" { engineStatus = "Python engine ready (local runtime)"; message = "Local Python health check passed" }
                else { report = output; message = "Source inspection complete. Export the report to review results." }
                progress = 1
            } catch {
                show(error, action: "Inspection")
                if command == "health" { engineStatus = "Python engine unavailable" }
            }
        }
    }
    func cancel() {
        job?.cancel(); ioCancellation?.cancel()
        if busy {jobTitle="Cancelling… Waiting for the current PDF step"}
        message = "Cancelling… Any PDFKit serialization already in progress must finish before cleanup. No output will be committed."
    }
    private func show(_ error: Error, action: String) {
        if error is CancellationError { message = "\(action) cancelled. The source and previous destination are unchanged." }
        else { presentOperationError(error); message = "\(action): \(operationGuidance?.title ?? "Review the operation")" }
    }
    var containsProtectedImports: Bool {
        pages.contains { page in
            page.sourceID.flatMap { importedSources[$0]?.requiresProtection } == true
        }
    }
    var requiresProtectedPageOutput: Bool {
        sourceSecurity?.encrypted == true || containsProtectedImports
    }
    func export(to destination: URL) async throws {
        guard !busy, let source = sourceReference, let snapshot = sourceSnapshot else { throw DocumentError.io("Export without an idle document") }
        if containsProtectedImports || (sourceSecurity?.encrypted == true && modifiedFromSource) { throw PDFSecurityError.protectionRequired }
        let request = ExportRequest(source: source, snapshot: snapshot, pages: pages, modified: requiresPageRebuild, sources:importedSources,protectedInputs:placementSources+recoveredProtections,engineResources:engineResources)
        let savedID = documentID, savedRevision = revision
        let cancellation = WorkCancellation(); ioCancellation = cancellation
        busy = true; jobTitle = modifiedFromSource ? "Exporting edited PDF" : "Copying original PDF bytes"; progress = 0
        let access = destination.startAccessingSecurityScopedResource()
        defer { if access { destination.stopAccessingSecurityScopedResource() }; ioCancellation = nil; busy = false }
        try await withTaskCancellationHandler(operation: {
            try await Task.detached {
                try ExportCoordinator.export(request, to: destination, cancellation: cancellation) { value in
                    Task { @MainActor in self.progress = value }
                }
            }.value
        }, onCancel: { cancellation.cancel() })
        if documentID == savedID, revision == savedRevision { savedPages = pages; recoveredUnsaved = false; clearDraft(); updateDirtyState() }
        progress = 1; message = "Saved current document atomically. Original source preserved."
    }
    func exportProtected(to destination:URL,options:PDFProtection)async throws{
        guard !busy,sourceSecurity?.restricted != true else{throw PDFSecurityError.ownerRequired}
        let request=try workingExportRequest(),savedID=documentID,savedRevision=revision,token=WorkCancellation()
        busy=true;ioCancellation=token;jobTitle="Encrypting and verifying PDF locally";progress=0
        let access=destination.startAccessingSecurityScopedResource()
        defer{if access{destination.stopAccessingSecurityScopedResource()};busy=false;ioCancellation=nil}
        try await withTaskCancellationHandler(operation:{try await Task.detached{
            try PDFSecurity.protectedExport(request,to:destination,options:options,cancellation:token){value in Task{@MainActor in self.progress=value}}
        }.value},onCancel:{token.cancel()})
        if documentID==savedID,revision==savedRevision{savedPages=pages;recoveredUnsaved=false;clearDraft();updateDirtyState();prefersProtectedExport=true}
        progress=1;message="Protected PDF saved atomically · AES-256 · Original preserved · Passwords not saved"
    }
    func saveProtectedDocument(reviewOutput:Bool=false)async->Bool{
        guard !busy,!presentingSave,sourceSecurity?.restricted != true,document != nil,let window=documentWindow ?? NSApp.keyWindow else{return false}
        guard PDFSecurity.available(resources:engineResources) else{presentOperationError(PDFSecurityError.unavailable);return false}
        presentingSave=true;defer{presentingSave=false}
        guard var options=await PasswordDialogs.protection(window:window) else{return false}
        defer{options.user="";options.owner=""}
        let name=(name as NSString).deletingPathExtension+"-protected.pdf"
        guard let url=await ExportCoordinator.chooseDestination(name:name,type:.pdf,window:window) else{return false}
        do{try await exportProtected(to:url,options:options);if reviewOutput{reviewPDFOutput(url,kind:.savedCopy)};return true}catch{presentOperationError(error);return false}
    }
    func saveDocument(reviewOutput:Bool=false) async -> Bool {
        if prefersProtectedExport || containsProtectedImports || (sourceSecurity?.encrypted == true && modifiedFromSource){return await saveProtectedDocument(reviewOutput:reviewOutput)}
        guard !busy, !presentingSave, document != nil, let window = documentWindow ?? NSApp.keyWindow else { return false }
        presentingSave = true
        defer { presentingSave = false }
        if modifiedFromSource, !(await ExportCoordinator.confirmSignatureChange(window: window)) { return false }
        let stem = (name as NSString).deletingPathExtension
        guard let url = await ExportCoordinator.chooseDestination(name: "\(stem)-\(modifiedFromSource ? "edited" : "copy").pdf", type: .pdf, window: window) else { return false }
        do { try await export(to: url);if reviewOutput{reviewPDFOutput(url,kind:.savedCopy)}; return true }
        catch { show(error, action: "Save As"); return false }
    }
    func save(reportOnly: Bool = false) {
        guard !interactionBlocked else { return }
        Task {
            if !reportOnly { _ = await saveDocument(reviewOutput:true); return }
            guard let report, let window = documentWindow ?? NSApp.keyWindow else { return }
            presentingSave = true
            defer { presentingSave = false }
            guard let url = await ExportCoordinator.chooseDestination(name: "SecurePDF-inspection.json", type: .json, window: window) else { return }
            busy = true; jobTitle = "Exporting inspection report"
            let cancellation = WorkCancellation(); ioCancellation = cancellation
            let source = sourceReference
            let snapshotProtection = try? sourceSnapshot.map { try ProtectedSource(url: $0) }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() }; busy = false; ioCancellation = nil }
            do {
                try await Task.detached {
                    try AtomicOutput.write(to: url, source: source, protectedCopies: snapshotProtection.map { [$0] } ?? [], cancellation: cancellation) { try report.write(to: $0) }
                }.value
                message = "Inspection report saved."
            } catch { show(error, action: "Report export") }
        }
    }
}

extension DocumentSession {
    func workingExportRequest(positions:[Int]?=nil,allowRestrictedPrint:Bool=false) throws -> ExportRequest {
        if sourceSecurity?.restricted == true && !allowRestrictedPrint{throw PDFSecurityError.ownerRequired}
        guard let source=sourceReference,let snapshot=sourceSnapshot,!pages.isEmpty else {throw DocumentError.invalidCommand}
        let positions=positions ?? Array(1...pages.count)
        try SplitPlan.validate(positions,count:pages.count)
        return ExportRequest(source:source,snapshot:snapshot,pages:positions.map{pages[$0-1]},
                             modified:requiresPageRebuild || positions != Array(1...pages.count),sources:importedSources,protectedInputs:placementSources+recoveredProtections,engineResources:engineResources)
    }
    func beginPrint() {
        beginPrintUsing(.pageScaleToFit)
    }
    func beginPrintAtActualSize(){beginPrintUsing(.pageScaleNone)}
    private func beginPrintUsing(_ scaling:PDFPrintScalingMode) {
        guard canPrintProtected else{presentOperationError(PDFSecurityError.ownerRequired);return}
        guard !interactionBlocked,document != nil,let window=documentWindow ?? NSApp.keyWindow else{return}
        Task {
            guard !interactionBlocked else{return}
            var prepared:PreparedPrint?
            let token=WorkCancellation()
            do {
                var request=try workingExportRequest(allowRestrictedPrint:canPrintProtected);request.source.encryptedSnapshot=nil
                let name=self.name
                busy=true;jobTitle="Preparing current document for Print";progress=0;ioCancellation=token
                prepared=try await withTaskCancellationHandler(operation:{
                    try await Task.detached{try PrintPreparation.prepare(request,name:name,cancellation:token,progress:{value in Task{@MainActor in self.progress=value}})}.value
                },onCancel:{token.cancel()})
                try token.check()
                busy=false;ioCancellation=nil;presentingPrint=true
                guard let prepared else{throw DocumentError.invalidPDF}
                let completed=try await PrintCoordinator().run(prepared,window:window,scaling:scaling)
                message=completed ? "Print job completed. Working document and source are unchanged.":"Print cancelled or could not finish. Working document and source are unchanged. Check printer settings if needed."
            }catch is CancellationError{message="Print preparation cancelled. Working document and source are unchanged."}
            catch{presentOperationError(error)}
            busy=false;ioCancellation=nil;presentingPrint=false
            if let prepared{Task.detached{try? FileManager.default.removeItem(at:prepared.root)}}
        }
    }
    func exportPagePositions(_ positions:[Int],to destination:URL,protection:PDFProtection?=nil) async throws {
        guard !busy,!transitionPending,!presentingSave,!presentingPageConfirmation,assemblySheet==nil,!splitPresented,!presentingPrint else {throw DocumentError.invalidCommand}
        try requireStructuralSupport()
        let request=try workingExportRequest(positions:positions)
        // Extract is a derived output even when the range covers the full document.
        if request.requiresProtectedOutput && protection == nil { throw PDFSecurityError.protectionRequired }
        let token=WorkCancellation()
        busy=true;jobTitle="Extracting pages to a new PDF";progress=0;ioCancellation=token
        let access=destination.startAccessingSecurityScopedResource()
        defer{if access{destination.stopAccessingSecurityScopedResource()};busy=false;ioCancellation=nil}
        do {try await withTaskCancellationHandler(operation:{
            try await Task.detached{try ExportCoordinator.export(request,to:destination,cancellation:token,progress:{value in Task{@MainActor in self.progress=value}},protection:protection)}.value
        },onCancel:{token.cancel()})}
        catch is CancellationError{message="Extraction cancelled. Working pages, source and previous destination are unchanged.";throw CancellationError()}
        message="\(positions.count) pages extracted to a new PDF. Working document, selection and saved state are unchanged."
    }
    func splitDocument(plan:SplitPlan,folder:URL,cancellation:WorkCancellation=WorkCancellation(),beforeFile:((Int)throws->Void)?=nil) async throws -> SplitReport {
        guard !busy,!transitionPending,!presentingSave,!presentingPageConfirmation,assemblySheet==nil,!extractPresented,!presentingPrint else {throw DocumentError.invalidCommand}
        try requireStructuralSupport();try plan.validate(count:pages.count)
        let request=try workingExportRequest()
        busy=true;jobTitle="Splitting into \(plan.outputs.count) PDFs";progress=0;ioCancellation=cancellation
        let access=folder.startAccessingSecurityScopedResource()
        defer{if access{folder.stopAccessingSecurityScopedResource()};busy=false;ioCancellation=nil}
        let report=await withTaskCancellationHandler(operation:{
            await Task.detached{SplitCoordinator.split(request,plan:plan,folder:folder,cancellation:cancellation,progress:{value in Task{@MainActor in self.progress=value}},beforeFile:beforeFile)}.value
        },onCancel:{cancellation.cancel()})
        message=report.summary;return report
    }
    func exportSelected(to destination: URL, extract: Bool = false, ids requestedIDs: Set<UUID>? = nil,
                        protection: PDFProtection? = nil,
                        cancellation: WorkCancellation = WorkCancellation(), beforeCommit: (() throws -> Void)? = nil) async throws {
        let ids = requestedIDs ?? selectedPageIDs
        guard canAct(on: ids), let source = sourceReference, let snapshot = sourceSnapshot else { throw DocumentError.invalidCommand }
        try requireStructuralSupport()
        let expectedID = documentID, expectedRevision = revision
        if extract && ids.count == pages.count { throw DocumentError.preservation("At least one page must remain. Use Export Selected as One PDF instead.") }
        let request = ExportRequest(source: source, snapshot: snapshot, pages: pages.filter { ids.contains($0.id) }, modified: true, sources:importedSources,protectedInputs:placementSources+recoveredProtections,engineResources:engineResources)
        busy = true; jobTitle = extract ? "Exporting before removal" : "Exporting \(ids.count) \(ids.count == 1 ? "page" : "pages")"; progress = 0; ioCancellation = cancellation
        let access = destination.startAccessingSecurityScopedResource()
        defer { if access { destination.stopAccessingSecurityScopedResource() }; busy = false; ioCancellation = nil }
        try await withTaskCancellationHandler(operation: {
            try await Task.detached {
                try ExportCoordinator.export(request, to: destination, cancellation: cancellation, progress: { value in
                    Task { @MainActor in self.progress = value }
                }, beforeCommit: beforeCommit, protection: protection)
            }.value
        }, onCancel: { cancellation.cancel() })
        // The atomic export commit has completed; cancellation after commit is success.
        busy = false
        if extract { try removeExtracted(ids: ids, documentID: expectedID, revision: expectedRevision) }
        message = extract ? "Export validated; \(ids.count) \(ids.count == 1 ? "page" : "pages") removed. Undo restores pages and keeps the exported file." : "\(ids.count) \(ids.count == 1 ? "page" : "pages") exported. Working document and saved checkpoint unchanged."
    }
    func beginSelectedExport(extract: Bool, ids requestedIDs: Set<UUID>? = nil) {
        let ids = requestedIDs ?? selectedPageIDs
        let requestPageCount=pages.count
        let expectedID = documentID, expectedRevision = revision
        guard canAct(on: ids), let window = documentWindow ?? NSApp.keyWindow else { return }
        Task {
            guard !interactionBlocked else { return }
            do { try requireStructuralSupport() } catch { presentOperationError(error); return }
            presentingSave = true
            if extract {
                let alert = NSAlert()
                let all = ids.count == pages.count
                alert.messageText = all ? "Keep at least one page" : "Extract and remove \(ids.count) \(ids.count == 1 ? "page" : "pages")?"
                alert.informativeText = all ? "All pages are selected. Export Selected creates a copy without removing pages." : "\(pages.count - ids.count) pages will remain. Removal happens only after the exported PDF is validated. Undo restores pages but does not delete the exported file."
                alert.addButton(withTitle: all ? "Export Selected" : "Extract and Remove"); alert.addButton(withTitle: "Cancel")
                let confirmed = await withCheckedContinuation { c in alert.beginSheetModal(for: window) { c.resume(returning: $0 == .alertFirstButtonReturn) } }
                if !confirmed { presentingSave = false; return }
            }
            var protection: PDFProtection?
            defer { protection = nil }
            if requiresProtectedPageOutput {
                protection = await PasswordDialogs.protection(window: window)
                guard protection != nil else { presentingSave = false; return }
            } else if !(await ExportCoordinator.confirmSignatureChange(window: window)) {
                presentingSave = false
                return
            }
            guard let destination = await ExportCoordinator.chooseDestination(name: "\((name as NSString).deletingPathExtension)-selected.pdf", type: .pdf, window: window) else { presentingSave = false; return }
            presentingSave = false
            do {
                try validateTargetRevision(documentID: expectedID, revision: expectedRevision)
                try await exportSelected(to: destination, extract: extract && ids.count < pages.count, ids: ids, protection: protection)
                reviewPDFOutput(destination,kind:extract && ids.count < requestPageCount ? .extracted:.exported)
            }
            catch { presentOperationError(error) }
        }
    }
    func splitPages(positions: [Int], folder: URL) async throws -> SplitReport {
        guard !interactionBlocked, let source = sourceReference, let snapshot = sourceSnapshot else { throw DocumentError.invalidCommand }
        try requireStructuralSupport()
        let request = ExportRequest(source: source, snapshot: snapshot, pages: pages, modified: true, sources:importedSources,protectedInputs:placementSources+recoveredProtections,engineResources:engineResources)
        let token = WorkCancellation(); ioCancellation = token; busy = true; jobTitle = "Splitting into separate PDFs"; progress = 0
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() }; busy = false; ioCancellation = nil }
        let stem = (name as NSString).deletingPathExtension
        let report = await withTaskCancellationHandler(operation: {
            await Task.detached {
                SplitCoordinator.split(request, positions: positions, stem: stem, folder: folder, cancellation: token) { value in
                    Task { @MainActor in self.progress = value }
                }
            }.value
        }, onCancel: { token.cancel() })
        message = report.summary
        return report
    }
    func chooseSplitFolder(selectedOnly: Bool, ids: Set<UUID>? = nil) {
        guard !interactionBlocked, let window = documentWindow ?? NSApp.keyWindow else { return }
        let positions = ids.map { targets in pages.enumerated().compactMap { targets.contains($0.element.id) ? $0.offset + 1 : nil } } ?? (selectedOnly ? selectedPositions : Array(1...max(1, pages.count)))
        let expectedID = documentID, expectedRevision = revision
        Task {
            guard !interactionBlocked else { return }
            do { try requireStructuralSupport() } catch { presentOperationError(error); return }
            presentingSave = true
            guard await ExportCoordinator.confirmSignatureChange(window: window) else { presentingSave = false; return }
            let panel = NSOpenPanel(); panel.delegate = nil; panel.allowedContentTypes = []; panel.allowsMultipleSelection = false
            panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
            panel.message = "Existing filenames cause the whole job to stop before writing. Choose an empty folder."
            let folder: URL? = await withCheckedContinuation { c in panel.beginSheetModal(for: window) { c.resume(returning: $0 == .OK ? panel.url : nil) } }
            presentingSave = false
            guard let folder else { return }
            do {
                try validateTargetRevision(documentID: expectedID, revision: expectedRevision)
                let report = try await splitPages(positions: positions, folder: folder)
                let alert = NSAlert(); alert.messageText = "Split results"
                alert.informativeText = report.summary + "\nOutput folder: \(folder.path)\nCreated: \(report.completed.joined(separator: ", "))\nPending/failed: \(report.pending.joined(separator: ", "))"
                alert.addButton(withTitle: "OK"); alert.addButton(withTitle: "Show Folder")
                alert.beginSheetModal(for: window) { if $0 == .alertSecondButtonReturn { NSWorkspace.shared.open(folder) } }
            } catch { presentOperationError(error) }
        }
    }
}
