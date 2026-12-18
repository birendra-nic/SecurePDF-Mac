import AppKit
import Foundation

enum PDFOutputKind:String,Sendable {
    case savedCopy="Saved copy",exported="Exported pages",extracted="Extracted pages"
    case merged="Merged PDF",compressed="Compressed PDF",redacted="Redacted PDF",searchable="Searchable PDF"
}

struct PDFOutputReview:Identifiable,Equatable,Sendable {
    let id=UUID()
    let url:URL
    let kind:PDFOutputKind
    var protectedSources:[ProtectedSource]=[]
    static func ==(a:Self,b:Self)->Bool {a.id==b.id}
}

@MainActor final class DocumentOpenRequest {
    let url:URL?
    weak var parent:NSWindow?
    let asTab:Bool
    var recovery: DraftChoice?
    var batchID:UUID?
    var reservedBytes=DocumentResourcePolicy.baseReservation
    let review:PDFOutputReview?
    init(url:URL?,parent:NSWindow?,asTab:Bool,review:PDFOutputReview?=nil) {
        self.url=url;self.parent=parent;self.asTab=asTab;self.review=review
    }
}

@MainActor enum NativeDocumentTabs {
    static let identifier="SecurePDF.Documents"
    static let didGroup=Notification.Name("SecurePDF.DidGroupDocumentTab")
    static func configure(_ window:NSWindow,parent:NSWindow?=nil,asTab:Bool=true,preserveRestoredState:Bool=false) {
        // AppKit may already have decoded the native stack/fullscreen state.
        // Re-inserting/re-selecting its member re-enters fullscreen and can
        // abort inside NSWindowStackController. Leave restored stacks alone.
        if preserveRestoredState {
            if window.tabGroup?.windows.count ?? 0 > 1 || window.styleMask.contains(.fullScreen) {return}
            if window.tabbingIdentifier != identifier {window.tabbingIdentifier=identifier}
            if window.tabbingMode != .disallowed {window.tabbingMode = .disallowed}
            return
        }
        if asTab,let parent,let group=window.tabGroup,group === parent.tabGroup {return}
        // Explicit runtime requests must still join their requested parent.
        // A newly created scene can inherit fullscreen presentation; the
        // restored-state branch above, not that style bit, identifies restore.
        // Restored SwiftUI windows may carry a different saved identifier.
        // Match only the hidden incoming window; never rewrite the restored
        // parent's identity/group while it owns a fullscreen Space.
        let targetIdentifier = asTab ? (parent?.tabbingIdentifier ?? identifier) : identifier
        if window.tabbingIdentifier != targetIdentifier {window.tabbingIdentifier=targetIdentifier}
        // Group explicitly: document routing must not depend on the user's
        // global “Prefer tabs” preference or merge an intentional New Window.
        if window.tabbingMode != .disallowed {window.tabbingMode = .disallowed}
        if asTab,let parent,parent !== window {
            // Insert once. Adding then moving within the same group can leave
            // AppKit's visible tab items out of sync with the window ordering.
            if let group=parent.tabGroup,let index=group.windows.firstIndex(where:{$0 === parent}) {
                group.insertWindow(window,at:index+1)
                group.selectedWindow=window
            } else {
                parent.addTabbedWindow(window,ordered:.above)
                window.tabGroup?.selectedWindow=window
            }
            // The original window may have had no tabGroup when its
            // refresh observer was installed. Rebind it on first insertion.
            NotificationCenter.default.post(name:didGroup,object:parent)
        }
        if window.tabGroup?.isTabBarVisible != true {window.toggleTabBar(nil)}
    }
    static func update(_ window:NSWindow,session:DocumentSession) {
        // AppKit emits KVO/titlebar layout even when assigned the same title.
        // This bridge also updates during fullscreen tab rehosting: keep those
        // updates idempotent instead of repeatedly invalidating native chrome.
        if window.isDocumentEdited != session.isDirty {window.isDocumentEdited=session.isDirty}
        let title=session.document == nil ? "New Tab":session.name
        if window.tab.title != title {window.tab.title=title}
        if window is PreparedDocumentWindow,window.title != title {window.title=title}
        let role=session.outputReviewContext.map{" · \($0.kind.rawValue)"} ?? ""
        let help=(session.document == nil ? "Open a PDF in this tab":session.name)+role+(session.isDirty ? " · Unsaved changes":"")
        if window.tab.toolTip != help {window.tab.toolTip=help}
    }
}

/// Native fullscreen tabs rehost the content surface. Invalidate it once after
/// selection/transition settles, without detaching PDFKit or changing its zoom.
@MainActor final class NativeTabDisplayRefresh {
    private weak var window:NSWindow?
    private weak var surfaceAnchor:NSView?
    private weak var lastHost:NSWindow?
    private var hasSurfaceAnchor=false
    private weak var observedGroup:NSWindowTabGroup?
    private var selectionObservation:NSKeyValueObservation?
    private var observers:[NSObjectProtocol]=[]
    private var pending:DispatchWorkItem?
    private weak var transitionHost:NSWindow?
    private var transitioning:Bool {transitionHost != nil}
    private let center:NotificationCenter
    private var selectionChanged:()->Void
    init(window:NSWindow,center:NotificationCenter = .default,selectionChanged:@escaping ()->Void = {}) {
        self.window=window
        self.center=center
        self.selectionChanged=selectionChanged
        for name in [NSWindow.willEnterFullScreenNotification,NSWindow.willExitFullScreenNotification] {
            observers.append(center.addObserver(forName:name,object:nil,queue:.main){[weak self] note in
                MainActor.assumeIsolated {
                    guard let self,self.ownsEvent(note) else{return}
                    self.transitionHost=note.object as? NSWindow;self.pending?.cancel();self.pending=nil
                }
            })
        }
        for name in [NativeDocumentTabs.didGroup,NSWindow.didBecomeKeyNotification,NSWindow.didEnterFullScreenNotification,NSWindow.didExitFullScreenNotification] {
            observers.append(center.addObserver(forName:name,object:nil,queue:.main){[weak self] note in
                MainActor.assumeIsolated {
                    guard let self,self.ownsEvent(note) else{return}
                    if note.name == NSWindow.didEnterFullScreenNotification || note.name == NSWindow.didExitFullScreenNotification {self.transitionHost=nil}
                    self.bindGroup();self.schedule()
                }
            })
        }
        bindGroup()
    }
    private func ownsEvent(_ note:Notification)->Bool {
        guard let event=note.object as? NSWindow,let window else{return false}
        // Do not latch a hidden tab into another member's transition: AppKit
        // may deliver the matching completion only to that member's host.
        return event === window || event === surfaceAnchor?.window || event === transitionHost
    }
    private func bindGroup() {
        let group=window?.tabGroup
        guard observedGroup !== group else{return}
        selectionObservation?.invalidate();observedGroup=group
        // selectedWindow is explicitly KVO-compliant in AppKit. Fullscreen can
        // swap tabs while retaining the same physical key window; key events
        // alone therefore do not cover tab selection (including overflow).
        selectionObservation=group?.observe(\.selectedWindow,options:[.new]){[weak self] _,_ in
            MainActor.assumeIsolated {self?.schedule()}
        }
    }
    func bindSurfaceAnchor(_ anchor:NSView) {
        let changed=surfaceAnchor !== anchor || lastHost !== anchor.window
        surfaceAnchor=anchor;lastHost=anchor.window;hasSurfaceAnchor=true
        bindGroup()
        if changed {schedule()}
    }
    func schedule(retries:Int = 4) {
        guard !transitioning,pending == nil,let window,
              window.tabGroup?.selectedWindow == nil || window.tabGroup?.selectedWindow === window else{return}
        let work=DispatchWorkItem{[weak self] in
            guard let self else{return};self.pending=nil
            guard !self.transitioning,let window=self.window,
                  window.tabGroup?.selectedWindow == nil || window.tabGroup?.selectedWindow === window else{return}
            // Logical ownership stays immutable, but the view's physical host
            // can change during native fullscreen tab rehosting. If the anchor
            // is temporarily detached, wait for viewDidMoveToWindow instead of
            // painting the old, hidden logical window.
            let host=self.hasSurfaceAnchor ? self.surfaceAnchor?.window:window
            guard let host,!host.isMiniaturized else{return}
            guard host.isVisible,let content=host.contentView,!content.bounds.isEmpty else {
                // During a Space handoff selection can precede ordering/layout.
                // Retry only the selected host, with a bounded backoff.
                if retries>0 {
                    DispatchQueue.main.asyncAfter(deadline:.now()+0.08) { [weak self] in
                        self?.schedule(retries:retries-1)
                    }
                }
                return
            }
            // AppKit can emit multiple KVO notifications for one handoff.
            // Activate commands only for the final visible selection, once.
            self.selectionChanged()
            content.needsLayout=true
            content.layoutSubtreeIfNeeded()
            content.needsDisplay=true
            host.displayIfNeeded()
        }
        pending=work;DispatchQueue.main.async(execute:work)
    }
    func stop() {
        pending?.cancel();pending=nil
        for observer in observers {center.removeObserver(observer)}
        selectionObservation?.invalidate();selectionObservation=nil;observedGroup=nil
        observers=[];window=nil;surfaceAnchor=nil;lastHost=nil;selectionChanged={}
    }
    deinit {
        pending?.cancel()
        selectionObservation?.invalidate()
        for observer in observers {center.removeObserver(observer)}
    }
}

extension DocumentSession {
    /// Call only after a user-visible PDF output was validated and committed.
    /// Internal snapshots, reports and failed/cancelled exports never use this.
    func reviewPDFOutput(_ url:URL,kind:PDFOutputKind,additionalSources:[ProtectedSource]=[]) {
        guard url.isFileURL,url.pathExtension.lowercased()=="pdf" else{return}
        let sources=(outputSourceProtections+additionalSources).reduce(into:[ProtectedSource]()) { result,value in
            guard !result.contains(where:{$0.url==value.url && $0.identity==value.identity}) else{return}
            var protection=value;protection.encryptedSnapshot=nil
            result.append(protection)
        }
        let review=PDFOutputReview(url:url,kind:kind,protectedSources:sources)
        latestPDFOutput=review
        outputReviewTask?.cancel()
        guard openOutputInNewTab != nil else{return}
        outputReviewTask=Task { @MainActor [weak self] in
            // A sheet binding can clear before AppKit finishes dismissing it.
            // Wait without blocking the actor; keep the originating tab/group.
            while !Task.isCancelled {
                guard let self,self.documentWindow != nil else{return}
                if !self.interactionBlocked,self.documentWindow?.attachedSheet == nil {
                    self.openOutputInNewTab?(review)
                    return
                }
                do {try await Task.sleep(nanoseconds:50_000_000)} catch{return}
            }
        }
    }
}
