import AppKit
import SwiftUI

final class PreparedDocumentWindow:NSWindow {
    var createDocumentTab:(()->Void)?
    override func newWindowForTab(_ sender:Any?) {createDocumentTab?()}
}

@MainActor extension ApplicationLifecycle {
    // A picker selection is a list of URLs, not simultaneous load jobs.
    // Reserve each load at the head of the queue, before creating its tab.
    func enqueueBatch(_ urls:[URL],parent:NSWindow?) {
        let batch=UUID()
        for url in urls {
            let id=UUID()
            let request=DocumentOpenRequest(url:url,parent:parent,asTab:true)
            request.batchID=batch
            request.reservedBytes=0
            pendingOpens[id]=request
            presentQueued(id)
        }
    }

    private func rejectBatch(_ request:DocumentOpenRequest) {
        guard let batch=request.batchID else{return}
        for (id,entry) in pendingOpens where entry.batchID==batch {
            pendingOpens.removeValue(forKey:id)
        }
    }

    /// Prepare new content offscreen; never expose an intermediate free window
    /// before grouping. Existing restored SwiftUI windows keep their own route.
    func presentQueued(_ id:UUID) {
        guard pendingOpens[id] != nil,!windowPresentations.contains(id) else{return}
        windowPresentations.append(id)
        guard !presentationRunning else{return}
        presentationRunning=true
        Task { @MainActor [weak self] in
            guard let self else{return}
            weak var originalParent:NSWindow?
            weak var previous:NSWindow?
            while let id=self.windowPresentations.first {
                // Limit concurrent PDF decodes, independently of tab count.
                if self.loadingReservations.count >= 2 {
                    try? await Task.sleep(nanoseconds:50_000_000)
                    continue
                }
                guard let request=self.pendingOpens[id] else{self.windowPresentations.removeFirst();continue}
                if request.batchID != nil {
                    if let parent=request.parent, let session=self.sessions[ObjectIdentifier(parent)],
                       session.document==nil && session.transitionPending {
                        try? await Task.sleep(nanoseconds:50_000_000)
                        continue
                    }
                    if !self.loadingReservations.isEmpty {
                        try? await Task.sleep(nanoseconds:50_000_000)
                        continue
                    }
                }
                if let url=request.url {
                    let estimate=await DocumentResourcePolicy.openingCost(url)
                    guard self.pendingOpens[id] != nil else{self.windowPresentations.removeFirst();continue}
                    request.reservedBytes=estimate
                    guard self.admitDocument(excluding:id,incoming:estimate) else {
                        self.rejectBatch(request);self.pendingOpens.removeValue(forKey:id);self.windowPresentations.removeFirst();continue
                    }
                }
                // Wait for sheets/Space transitions to complete. Never clear a
                // fullscreen style bit or steal AppKit's transition delegate.
                var waits=0
                while let parent=request.parent ?? self.activeSession?.documentWindow,
                      parent.attachedSheet != nil || self.isTransitioning(parent) {
                    waits += 1
                    if waits >= 200 {break}
                    try? await Task.sleep(nanoseconds:50_000_000)
                }
                if waits >= 200 {
                    self.pendingOpens.removeValue(forKey:id)
                    self.rejectBatch(request)
                    self.reportOpenRejection("The window is still changing fullscreen state or showing a dialog. Finish that transition, then choose Open again. Existing documents remain open.")
                } else if self.admitDocument(excluding:id,incoming:request.reservedBytes) {
                    let parent = request.parent
                    if request.asTab, let parent, parent === originalParent, let previous,
                       let group=parent.tabGroup, group === previous.tabGroup {
                        request.parent=previous
                    }
                    originalParent=parent
                    self.presentPreparedWindow(id)
                    previous=self.activeSession?.documentWindow
                } else {self.rejectBatch(request);self.pendingOpens.removeValue(forKey:id)}
                self.windowPresentations.removeFirst()
                // Serialize native stack mutations across main run-loop turns.
                try? await Task.sleep(nanoseconds:150_000_000)
            }
            self.presentationRunning=false
        }
    }
    func isTransitioning(_ window:NSWindow)->Bool {
        (window.tabGroup?.windows ?? [window]).contains{transitioningWindows.contains(ObjectIdentifier($0))}
    }
    func presentPreparedWindow(_ id:UUID) {
        guard let request=pendingOpens[id] else{return}
        let window=prepareDocumentWindow(requestID:id)
        if !request.asTab || window.tabGroup == nil {window.center()}
        window.makeKeyAndOrderFront(nil)
        if let session=sessions[ObjectIdentifier(window)] {activate(session)}
    }
    func prepareDocumentWindow(requestID:UUID?,restoredIdentifier:NSUserInterfaceItemIdentifier?=nil)->NSWindow {
        let session=DocumentSession(recentFiles:recents,draftStore:draftStore,recoveryEnabled:true)
        let window=PreparedDocumentWindow(contentRect:NSRect(x:0,y:0,width:1100,height:780),
            styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.identifier=restoredIdentifier ?? NSUserInterfaceItemIdentifier("SecurePDF.Native."+(requestID?.uuidString ?? UUID().uuidString))
        window.restorationClass=NativeDocumentWindowRestorer.self
        window.isRestorable = !reopenTabs
        window.createDocumentTab={ [weak self,weak window] in
            guard let self,let window,let id=self.queueEmpty(relativeTo:window,asTab:true) else{return}
            self.presentQueued(id)
        }
        window.minSize=NSSize(width:760,height:640)
        window.tabbingMode = .disallowed
        window.tabbingIdentifier=NativeDocumentTabs.identifier
        let owner=WindowLifecycle(session:session,lifecycle:self,requestID:requestID,restoredNativeWindow:restoredIdentifier != nil)
        wireNewDocument(session)
        let root=DocumentWorkspace(session:session,nativeHosted:true)
            .focusedSceneValue(\.workspaceSession,session)
            .background(DocumentWindowBridge(session:session,lifecycle:self,requestID:requestID,owner:owner).frame(width:0,height:0))
        window.contentViewController=NSHostingController(rootView:root)
        let controller=NSWindowController(window:window)
        ownedWindows[ObjectIdentifier(window)]=controller
        window.contentView?.layoutSubtreeIfNeeded()
        let toolbar=NativeDocumentToolbar(session:session)
        nativeToolbars[ObjectIdentifier(window)]=toolbar
        window.toolbar=toolbar.toolbar;window.toolbarStyle = .unified
        // The restoration path never groups/selects/orders a window. AppKit
        // applies decoded stack/Space state after the completion callback.
        owner.attach(window)
        NativeDocumentTabs.update(window,session:session)
        return window
    }
    func openAdmittedDocument(_ session:DocumentSession,url:URL,window:NSWindow,reservation:UInt64,recovery:DraftChoice? = nil) {
        let key=ObjectIdentifier(window);loadingReservations[key]=reservation
        Task { @MainActor [weak self,weak session] in
            defer{self?.loadingReservations.removeValue(forKey:key)}
            guard let session else { return }
            if let recovery {
                do { try await session.recover(recovery.record.id, choice: recovery) }
                catch { session.presentOperationError(error) }
                return
            }
            guard await session.prepareToLeave() else{return}
            await session.openPasswordFlow(url)
        }
    }
    func wireNewDocument(_ session:DocumentSession) {
        session.openInNewWindow={ [weak self,weak session] url in
            guard let self,let id=self.queueOpen(url,relativeTo:session?.documentWindow) else{return}
            self.presentQueued(id)
        }
        session.openOutputInNewTab={ [weak self,weak session] review in
            guard let self,let id=self.queueOpen(review.url,relativeTo:session?.documentWindow,review:review) else{return}
            self.presentQueued(id)
        }
        createTab={ [weak self] parent in
            guard let self,let id=self.queueEmpty(relativeTo:parent,asTab:true) else{return}
            self.presentQueued(id)
        }
    }
}

@MainActor final class NativeDocumentWindowRestorer:NSObject,NSWindowRestoration {
    static weak var lifecycle:ApplicationLifecycle?
    static func restoreWindow(withIdentifier identifier:NSUserInterfaceItemIdentifier,state:NSCoder,
                              completionHandler:@escaping (NSWindow?,Error?)->Void) {
        guard let lifecycle else {
            completionHandler(nil,NSError(domain:"SecurePDF.WindowRestoration",code:1,
                userInfo:[NSLocalizedDescriptionKey:"The document workspace is not ready. Use Open or Recover Unsaved Drafts."]))
            return
        }
        completionHandler(lifecycle.prepareDocumentWindow(requestID:nil,restoredIdentifier:identifier),nil)
    }
}
