import SwiftUI
import AppKit

@MainActor final class ApplicationLifecycle: NSObject, NSApplicationDelegate, ObservableObject {
    let recents = RecentFiles()
    let draftStore: DraftStore?
    private(set) lazy var emptySession = DocumentSession(recentFiles: recents)
    @Published private(set) var activeSession: DocumentSession?
    private(set) var sessions: [ObjectIdentifier: DocumentSession] = [:]
    var loadingReservations:[ObjectIdentifier:UInt64]=[:]
    var pendingOpens: [UUID: DocumentOpenRequest] = [:]
    var createTab:((NSWindow?)->Void)?
    private var sleepTasks:[ObjectIdentifier:Task<Void,Never>] = [:]
    var sleepDelay: UInt64 = 15_000_000_000
    @Published var reopenTabs = UserDefaults.standard.bool(forKey:TabResume.preference) {
        didSet {
            UserDefaults.standard.set(reopenTabs,forKey:TabResume.preference)
            if !reopenTabs { UserDefaults.standard.removeObject(forKey:TabResume.key) }
            for controller in ownedWindows.values { controller.window?.isRestorable = !reopenTabs }
        }
    }
    private var memoryPressure:DispatchSourceMemoryPressure?
    private var pressureState:DocumentMemoryPressure = .normal
    var currentMemoryPressure:()->DocumentMemoryPressure? = DocumentResourcePolicy.currentPressure
    var availableMemory:()->UInt64? = DocumentResourcePolicy.availableMemory
    var physicalMemory:()->UInt64 = {ProcessInfo.processInfo.physicalMemory}
    var residentMemory:()->UInt64 = DocumentResourcePolicy.residentBytes
    var admissionNotice:((String)->Void)?
    private var admissionAlert:NSAlert?
    private var openPanel: NSOpenPanel?
    private var deciding = false
    private var offeredRecovery = false
    var nativeToolbars:[ObjectIdentifier:NativeDocumentToolbar]=[:]
    var ownedWindows:[ObjectIdentifier:NSWindowController]=[:]
    var windowPresentations:[UUID]=[]
    var presentationRunning=false
    var transitioningWindows:Set<ObjectIdentifier>=[]
    private var transitionObservers:[NSObjectProtocol]=[]
    private(set) var isRestoringWindows=true
    private var restorationObserver:NSObjectProtocol?
    private var restorationCompletions:[()->Void]=[]

    override convenience init() { self.init(draftStore: try? DraftStore.local()) }

    init(draftStore: DraftStore?) {
        self.draftStore = draftStore
        super.init()
        NativeDocumentWindowRestorer.lifecycle=self
        let pressure=DispatchSource.makeMemoryPressureSource(eventMask:[.normal,.warning,.critical],queue:.main)
        pressure.setEventHandler{[weak self,weak pressure] in
            MainActor.assumeIsolated {
                guard let self,let pressure else{return}
                self.recordMemoryPressure(pressure.data)
            }
        }
        memoryPressure=pressure;pressure.resume()
        for name in [NSWindow.willEnterFullScreenNotification,NSWindow.willExitFullScreenNotification,NSWindow.didEnterFullScreenNotification,NSWindow.didExitFullScreenNotification] {
            transitionObservers.append(NotificationCenter.default.addObserver(forName:name,object:nil,queue:.main){[weak self] note in
                MainActor.assumeIsolated {
                    guard let self,let window=note.object as? NSWindow else{return}
                    if name == NSWindow.willEnterFullScreenNotification || name == NSWindow.willExitFullScreenNotification {
                        self.transitioningWindows.insert(ObjectIdentifier(window))
                    } else {self.transitioningWindows.remove(ObjectIdentifier(window))}
                }
            })
        }
        restorationObserver=NotificationCenter.default.addObserver(forName:NSApplication.didFinishRestoringWindowsNotification,object:nil,queue:.main){[weak self] _ in
            // Let already-queued bridge attachments bind before runtime-only
            // unvalued scenes can be interpreted as native '+' requests.
            DispatchQueue.main.async{[weak self] in self?.finishInitialWindowRestoration()}
        }
    }
    func finishInitialWindowRestoration(){
        guard isRestoringWindows else{return}
        isRestoringWindows=false
        let completions=restorationCompletions;restorationCompletions=[]
        completions.forEach{$0()}
    }
    func afterInitialWindowRestoration(_ action:@escaping ()->Void){
        if isRestoringWindows {restorationCompletions.append(action)} else {action()}
    }
    deinit {for observer in transitionObservers {NotificationCenter.default.removeObserver(observer)};memoryPressure?.cancel();if let restorationObserver {NotificationCenter.default.removeObserver(restorationObserver)}}

    func recordMemoryPressure(_ event:DispatchSource.MemoryPressureEvent) {
        pressureState=event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : .normal
        if pressureState != .normal {
            updateTabActivity(immediate:true)
            Task {await ThumbnailRenderer.shared.clearCache()}
        }
    }
    func admitDocument(excluding:UUID?=nil,incoming:UInt64=DocumentResourcePolicy.baseReservation)->Bool {
        // Sleep/wake and coalesced notifications can retain an earlier warning.
        // Reconcile with a fresh signal before rejecting a user's retry.
        if let current=currentMemoryPressure() {pressureState=current}
        let queued=pendingOpens.filter{$0.key != excluding}.values.reduce(UInt64(0)) {sum,request in
            let (next,overflow)=sum.addingReportingOverflow(request.reservedBytes);return overflow ? UInt64.max:next
        }
        let reserved=loadingReservations.values.reduce(queued) {sum,value in
            let (next,overflow)=sum.addingReportingOverflow(value);return overflow ? UInt64.max:next
        }
        guard let reason=DocumentResourcePolicy.rejection(open:sessions.count,pending:pendingOpens.count,
            pressure:pressureState,resident:residentMemory(),physical:physicalMemory(),
            pendingBytes:reserved,incoming:incoming,available:availableMemory()) else{return true}
        reportOpenRejection(reason)
        return false
    }
    func reportOpenRejection(_ reason:String) {
        if let admissionNotice {admissionNotice(reason);return}
        guard admissionAlert == nil else{return}
        let alert=NSAlert();alert.messageText="Cannot Open Another Document";alert.informativeText=reason
        alert.addButton(withTitle:"OK");admissionAlert=alert
        if let parent=activeSession?.documentWindow,parent.attachedSheet == nil {
            alert.beginSheetModal(for:parent){[weak self] _ in self?.admissionAlert=nil}
        } else {alert.runModal();admissionAlert=nil}
    }

    func queueOpen(_ url: URL,relativeTo parent:NSWindow?=nil,review:PDFOutputReview?=nil) -> UUID? {
        guard admitDocument() else{return nil}
        let parent=parent ?? activeSession?.documentWindow
        let id = UUID()
        pendingOpens[id] = DocumentOpenRequest(url:url,parent:parent,asTab:DocumentResourcePolicy.useNativeTab(requested:true,parentFullscreen:parent?.styleMask.contains(.fullScreen) == true),review:review)
        return id
    }
    func queueEmpty(relativeTo parent:NSWindow?,asTab:Bool) -> UUID? {
        guard admitDocument() else{return nil}
        let id=UUID();pendingOpens[id]=DocumentOpenRequest(url:nil,parent:parent,asTab:DocumentResourcePolicy.useNativeTab(requested:asTab,parentFullscreen:parent?.styleMask.contains(.fullScreen) == true));return id
    }
    func takeOpen(_ id: UUID?) -> DocumentOpenRequest? { id.flatMap {pendingOpens.removeValue(forKey: $0)} }
    func tabParent(for request:DocumentOpenRequest?,excluding window:NSWindow)->NSWindow? {
        guard request?.asTab == true else{return nil}
        if let parent=request?.parent,parent !== window,sessions[ObjectIdentifier(parent)] != nil{return parent}
        if let parent=activeSession?.documentWindow,parent !== window,sessions[ObjectIdentifier(parent)] != nil{return parent}
        return nil
    }

    func choosePDFWithoutWindow(open: @escaping (URL) -> Void) {
        guard openPanel == nil else { return }
        let panel = NativePanels.pdfOpen(multiple:true)
        openPanel = panel
        panel.begin { [weak self] response in
            self?.openPanel = nil
            if response == .OK {
                if panel.urls.count>1 {self?.enqueueBatch(panel.urls,parent:nil)}
                else if let url=panel.urls.first {open(url)}
            }
        }
    }

    func register(_ session: DocumentSession, window: NSWindow, opening: Bool) {
        session.tabLifecycle=self
        sessions[ObjectIdentifier(window)] = session
        if window.isKeyWindow || activeSession == nil { activeSession = session }
        if !offeredRecovery && !opening {
            offeredRecovery = true
            draftStore?.scavenge()
            session.showRecoveryIfAvailable()
        }
    }

    func activate(_ session: DocumentSession) {
        if activeSession !== session { activeSession = session }
        updateTabActivity(immediate:false)
    }

    // Only discard regenerable previews. Keep the PDFView, per-document
    // history, private snapshot and jobs alive even on critical pressure.
    func updateTabActivity(immediate:Bool) {
        for (key,session) in sessions {
            guard let window=session.documentWindow else { continue }
            if !Self.hiddenTab(window) {
                sleepTasks.removeValue(forKey:key)?.cancel()
                if session.previewsSuspended { session.previewsSuspended=false }
            } else if immediate {
                sleepTasks.removeValue(forKey:key)?.cancel()
                if !session.previewsSuspended { session.previewsSuspended=true }
            } else if !session.previewsSuspended && sleepTasks[key] == nil {
                let delay=sleepDelay
                sleepTasks[key]=Task { [weak self,weak session,weak window] in
                    do {try await Task.sleep(nanoseconds:delay)} catch {return}
                    self?.sleepTasks.removeValue(forKey:key)
                    if let window, Self.hiddenTab(window) {session?.previewsSuspended=true}
                }
            }
        }
    }
    private static func hiddenTab(_ window:NSWindow)->Bool {
        guard let selected=window.tabGroup?.selectedWindow else {return false}
        return selected !== window
    }

    func unregister(_ window: NSWindow) {
        sleepTasks.removeValue(forKey:ObjectIdentifier(window))?.cancel()
        transitioningWindows.remove(ObjectIdentifier(window))
        ownedWindows.removeValue(forKey:ObjectIdentifier(window))
        nativeToolbars.removeValue(forKey:ObjectIdentifier(window))
        loadingReservations.removeValue(forKey:ObjectIdentifier(window))
        let closed = sessions.removeValue(forKey: ObjectIdentifier(window))
        if activeSession === closed {
            activeSession = NSApp.orderedWindows.lazy.compactMap { self.sessions[ObjectIdentifier($0)] }.first
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing=false
        Task.detached { SecureFileAccess.prepareWorkspaces() }
        afterInitialWindowRestoration { [weak self] in self?.resumeAtLaunch() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        for session in sessions.values { session.closeDocumentNow() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !deciding else { return .terminateCancel }
        let windows = Array(sessions.values)
        guard !windows.isEmpty else { UserDefaults.standard.removeObject(forKey:TabResume.key); return .terminateNow }
        deciding = true
        Task {
            var checked: [(DocumentSession, UUID?, UInt64)] = []
            var allowed = true
            for session in windows {
                guard await session.prepareToLeave() else { allowed = false; break }
                checked.append((session, session.documentID, session.revision))
            }
            allowed = allowed && sessions.count == windows.count && checked.allSatisfy {
                $0.0.documentID == $0.1 && $0.0.revision == $0.2 && !$0.0.interactionBlocked
            }
            if allowed { saveTabLayout() }
            deciding = false
            sender.reply(toApplicationShouldTerminate: allowed)
        }
        return .terminateLater
    }
}

@MainActor final class DocumentWindowAnchor:NSView {
    var moved:((DocumentWindowAnchor)->Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async{[weak self] in guard let self else{return};self.moved?(self)}
    }
}

struct DocumentWindowBridge: NSViewRepresentable {
    let session: DocumentSession
    let lifecycle: ApplicationLifecycle
    let requestID: UUID?
    var owner:WindowLifecycle?=nil
    func makeCoordinator() -> WindowLifecycle { owner ?? WindowLifecycle(session: session, lifecycle: lifecycle, requestID: requestID) }
    func makeNSView(context: Context) -> NSView {
        let view = DocumentWindowAnchor()
        let coordinator=context.coordinator
        view.moved={[weak coordinator] in coordinator?.attach($0.window,anchor:$0)}
        DispatchQueue.main.async { context.coordinator.attach(view.window,anchor:view) }
        return view
    }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async { context.coordinator.attach(view.window,anchor:view) }
    }
}

@MainActor final class WindowLifecycle: NSObject, NSWindowDelegate {
    private let session: DocumentSession
    private weak var lifecycle: ApplicationLifecycle?
    private let requestID: UUID?
    private let restoredNativeWindow:Bool
    private weak var previous: NSWindowDelegate?
    private weak var window: NSWindow?
    private var displayRefresh:NativeTabDisplayRefresh?
    private weak var surfaceAnchor:NSView?
    private var closed=false
    private var approvedClose = false
    private var deciding = false
    init(session: DocumentSession, lifecycle: ApplicationLifecycle, requestID: UUID?,restoredNativeWindow:Bool=false) {
        self.session = session; self.lifecycle = lifecycle; self.requestID = requestID;self.restoredNativeWindow=restoredNativeWindow
    }
    func attach(_ window: NSWindow?,anchor:NSView?=nil) {
        if let anchor {surfaceAnchor=anchor}
        // AppKit may rehost the selected tab's content view in another native
        // window. That physical NSView.window is not a new document owner.
        // Bind a scene once, retaining its original logical window identity.
        guard let window=self.window ?? session.documentWindow ?? window else { return }
        if self.window == nil {
            // Install once. During native fullscreen/tab transitions AppKit may
            // temporarily replace the delegate. A SwiftUI view update must not
            // steal it back or replace our original forwarding target with that
            // transition delegate: doing so interrupts AppKit's Space handoff.
            previous = window.delegate
            window.delegate = self
            self.window = window
            session.documentWindow = window
            var request = requestID.flatMap { lifecycle?.takeOpen($0) }
            if !restoredNativeWindow,request == nil,requestID == nil,lifecycle?.isRestoringWindows == false,
               lifecycle?.admitDocument() == false {
                // A native + can bypass the SwiftUI command. This new empty
                // scene owns no source/history; close only it, never an older
                // restored UUID or a document with unsaved edits.
                DispatchQueue.main.async { [weak window] in window?.close() }
                return
            }
            // SwiftUI's native + responder can create an unvalued WindowGroup
            // scene directly. Treat it as New Tab when a workspace exists;
            // explicit New Window always carries its own asTab:false request.
            // A restored UUID has no entry in the new process's pending queue.
            // It is not a new '+' request. AppKit owns restored group/selection
            // and fullscreen state; never regroup it while decoding startup.
            if !restoredNativeWindow,request == nil,requestID == nil,lifecycle?.isRestoringWindows == false,
               let parent=lifecycle?.activeSession?.documentWindow,parent !== window {
                request=DocumentOpenRequest(url:nil,parent:parent,asTab:true)
            }
            let parent=lifecycle?.tabParent(for:request,excluding:window)
            lifecycle?.register(session, window: window, opening: request?.url != nil)
            NativeDocumentTabs.configure(window,parent:parent,asTab:request?.asTab ?? false,preserveRestoredState:request == nil)
            lifecycle?.afterInitialWindowRestoration{[weak self] in self?.installDisplayRefresh()}
            session.outputReviewContext=request?.review
            if let url=request?.url {
                if let lifecycle {lifecycle.openAdmittedDocument(session,url:url,window:window,reservation:request?.reservedBytes ?? DocumentResourcePolicy.baseReservation,recovery:request?.recovery)}
                else {session.open(url)}
            }
        }
        if let anchor {displayRefresh?.bindSurfaceAnchor(anchor)}
        NativeDocumentTabs.update(window,session:session)
    }
    private func installDisplayRefresh(){
        guard !closed,displayRefresh == nil,let window else{return}
        displayRefresh=NativeTabDisplayRefresh(window:window){[weak self] in
            guard let self,let lifecycle=self.lifecycle else{return}
            if self.window?.isKeyWindow == true || self.surfaceAnchor?.window?.isKeyWindow == true { lifecycle.activate(self.session) }
            else { lifecycle.updateTabActivity(immediate:false) }
        }
        if let surfaceAnchor {displayRefresh?.bindSurfaceAnchor(surfaceAnchor)}
    }
    @objc func newWindowForTab(_ sender:Any?) {lifecycle?.createTab?(window)}
    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (previous?.responds(to: selector) ?? false)
    }
    override func forwardingTarget(for selector: Selector!) -> Any? { previous }
    func windowDidBecomeKey(_ notification: Notification) {
        lifecycle?.activate(session)
        previous?.windowDidBecomeKey?(notification)
    }
    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? { session.editUndoManager }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if approvedClose { return previous?.windowShouldClose?(sender) ?? true }
        guard !deciding else { return false }
        deciding = true
        Task {
            let allowed = await session.prepareToLeave()
            deciding = false
            if allowed { approvedClose = true; sender.performClose(nil); approvedClose = false }
        }
        return false
    }
    func windowWillClose(_ notification: Notification) {
        closed=true
        displayRefresh?.stop();displayRefresh=nil
        session.closeDocumentNow()
        if let window { lifecycle?.unregister(window) }
        previous?.windowWillClose?(notification)
    }
}
