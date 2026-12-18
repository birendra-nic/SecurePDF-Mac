import AppKit
import PDFKit

/// Opt-in, clean quit only. Never serialize passwords, PDF bytes or text.
struct TabResume: Codable, Sendable {
    static let preference="reopenCleanTabs"
    static let key="cleanTabLayout.v1"
    let bookmark:Data
    let identity:FileIdentity
    let page:Int
    let zoom:Int?
    let selection:[Int]
    let selected:Bool

    @MainActor init?(_ session:DocumentSession,selected:Bool) {
        guard let source=session.restorableSource,
              let bookmark=RecentFiles.bookmark(for:source.url) else {return nil}
        self.bookmark=bookmark
        identity=source.identity
        page=session.currentPage
        zoom=session.isFitToWindow ? nil : Int((session.zoomScale*100).rounded())
        selection=session.selectedPositions
        self.selected=selected
    }

    func resolve()->URL? {
        var stale=false
        let options:URL.BookmarkResolutionOptions=[.withoutMounting,.withoutUI]
        guard let url=(try? URL(resolvingBookmarkData:bookmark,options:options.union(.withSecurityScope),
                               bookmarkDataIsStale:&stale)) ??
                (try? URL(resolvingBookmarkData:bookmark,options:options,bookmarkDataIsStale:&stale)),
              url.isFileURL,url.pathExtension.lowercased()=="pdf" else {return nil}
        let scoped=url.startAccessingSecurityScopedResource()
        defer {if scoped {url.stopAccessingSecurityScopedResource()}}
        guard (try? ProtectedSource(url:url).identity)==identity,
              FileManager.default.isReadableFile(atPath:url.path) else {return nil}
        return url
    }

    @MainActor func apply(to session:DocumentSession) {
        guard session.restorableSource?.identity==identity,!session.interactionBlocked else{return}
        if let zoom {session.setZoom(percent:zoom)} else {session.fitWidth()}
        if page>0,page<=session.pages.count {session.goToPage(id:session.pages[page-1].id)}
        session.selectedPageIDs=Set(selection.compactMap {position in
            guard position>0,position<=session.pages.count else{return nil}
            return session.pages[position-1].id
        })
    }
}

@MainActor extension ApplicationLifecycle {
    func tabLayout()->[[TabResume]] {
        var visited=Set<ObjectIdentifier>()
        var result=[[TabResume]]()
        let windows=sessions.values.compactMap(\.documentWindow).sorted {
            $0 === activeSession?.documentWindow && $1 !== activeSession?.documentWindow
        }
        for window in windows where !visited.contains(ObjectIdentifier(window)) {
            let members=window.tabGroup?.windows ?? [window]
            let group=members.compactMap { member -> TabResume? in
                let key=ObjectIdentifier(member)
                guard visited.insert(key).inserted,let session=sessions[key] else{return nil}
                return TabResume(session,selected:(window.tabGroup?.selectedWindow ?? window) === member)
            }
            if !group.isEmpty { result.append(group) }
        }
        return result
    }

    func saveTabLayout() {
        let layout=reopenTabs ? tabLayout() : []
        let data=layout.isEmpty ? nil : try? PropertyListEncoder().encode(layout)
        UserDefaults.standard.set(data,forKey:TabResume.key)
    }

    func resumeAtLaunch() {
        guard reopenTabs,let data=UserDefaults.standard.data(forKey:TabResume.key),
              let groups=try? PropertyListDecoder().decode([[TabResume]].self,from:data) else{return}
        // Consume once. A crash or bad input must never create a relaunch loop.
        UserDefaults.standard.removeObject(forKey:TabResume.key)
        Task { await restoreTabs(groups) }
    }

    func restoreTabs(_ groups:[[TabResume]]) async {
        // Do not insert into AppKit's decoding stacks. Only reuse a single
        // empty, settled window. Never close or repurpose an occupied session.
        guard !isRestoringWindows else{return}
        var first=activeSession
        var foreground:NSWindow?
        var skipped=0
        for group in groups {
            var parent:NSWindow?
            var selected:NSWindow?
            for item in group {
                guard reopenTabs,!Task.isCancelled else{return}
                guard let url=await Task.detached(operation:{item.resolve()}).value else{skipped+=1;continue}
                let cost=await DocumentResourcePolicy.openingCost(url)
                guard reopenTabs,!presentationRunning,pendingOpens.isEmpty,
                      admitDocument(incoming:cost) else{return}
                let window:NSWindow
                if let empty=first,empty.document==nil,!empty.interactionBlocked,
                   let w=empty.documentWindow,w.attachedSheet==nil,!isTransitioning(w),
                   (w.tabGroup?.windows.count ?? 1)==1 {
                    window=w
                } else {
                    if let parent {
                        guard sessions[ObjectIdentifier(parent)] != nil,!isTransitioning(parent),
                              parent.attachedSheet==nil else{return}
                    }
                    guard let id=queueEmpty(relativeTo:parent,asTab:parent != nil) else{return}
                    window=prepareDocumentWindow(requestID:id)
                    window.makeKeyAndOrderFront(nil)
                }
                first=nil
                let key=ObjectIdentifier(window)
                guard let session=sessions[key],session.document==nil,!session.interactionBlocked else{return}
                loadingReservations[key]=cost
                defer {loadingReservations.removeValue(forKey:key)}
                // No automatic password prompt for a source changed since quit.
                do {try await session.loadDocument(at:url)}
                catch {session.message="Could not restore this PDF. Use Open to try again.";skipped+=1;continue}
                guard sessions[key] === session else{return}
                item.apply(to:session)
                parent=window
                if item.selected {selected=window}
                try? await Task.sleep(nanoseconds:150_000_000)
            }
            if let target=selected ?? parent,sessions[ObjectIdentifier(target)] != nil {
                target.makeKeyAndOrderFront(nil)
                if foreground==nil {foreground=target}
            }
        }
        if let foreground,let session=sessions[ObjectIdentifier(foreground)] {
            foreground.makeKeyAndOrderFront(nil)
            activate(session)
        }
        if skipped>0 {activeSession?.message="Skipped \(skipped) unavailable PDF(s). Use Open to locate them."}
    }
}
