import SwiftUI
import PDFKit

struct ThumbnailKey: Hashable, Sendable {
    let documentID: UUID
    let pageID: UUID
    let snapshot: URL
    let sourceIndex: Int
    let rotation: Int
    var drawings:[DrawingAnnotation] = []
    var crop:PageRectangle? = nil
    var cacheKey: NSString { "\(documentID)-\(snapshot.path)-\(pageID)-\(sourceIndex)-\(rotation)-\(drawings.hashValue)-\(crop?.hashValue ?? 0)" as NSString }
}

final class ThumbnailImage: @unchecked Sendable {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

// A serial background renderer. Only small images are cached, never full-page
// image buffers or PDFKit documents shared with the canvas/main actor.
actor ThumbnailRenderer {
    static let shared = ThumbnailRenderer()
    private let cache = NSCache<NSString, ThumbnailImage>()
    // Track only weak references. NSCache and visible rows can share a
    // single CGImage and must not be counted twice.
    private struct PreviewBuffer {
        let document:UUID
        weak var value:ThumbnailImage?
    }
    private var buffers:[PreviewBuffer]=[]
    func previewBytes(for id:UUID) -> Int {
        buffers.removeAll { $0.value == nil }
        return buffers.reduce(0) { sum,buffer in
            guard buffer.document == id,let image=buffer.value?.image else{return sum}
            return sum + image.bytesPerRow * image.height
        }
    }
    private var sourceURL: URL?
    private var sourceDocument: PDFDocument?
    private var originalCrops:[Int:CGRect]=[:]
    private let pressureSource: DispatchSourceMemoryPressure
    init() {
        cache.countLimit = 48; cache.totalCostLimit = 16 * 1024 * 1024
        pressureSource=DispatchSource.makeMemoryPressureSource(eventMask:[.warning,.critical],queue:.global(qos:.utility))
        pressureSource.setEventHandler { [weak self] in Task {await self?.clearCache()} }
        pressureSource.resume()
    }
    deinit {pressureSource.cancel()}
    func clearCache() { cache.removeAllObjects(); sourceDocument = nil; sourceURL = nil; originalCrops=[:] }
    func render(_ key: ThumbnailKey) throws -> ThumbnailImage {
        try Task.checkCancellation()
        if let existing = cache.object(forKey: key.cacheKey) { return existing }
        let result = try autoreleasepool { () throws -> ThumbnailImage in
            if sourceURL != key.snapshot {
                sourceDocument = PDFDocument(url: key.snapshot); sourceURL = key.snapshot; originalCrops=[:]
            }
            guard let page = sourceDocument?.page(at: key.sourceIndex) else { throw DocumentError.invalidPDF }
            // PDFThumbnailView normalizes orientation. Explicitly render an
            // upright page (including annotation appearances), then apply the
            // absolute model rotation once. This also handles /Rotate on open.
            let original=originalCrops[key.sourceIndex] ?? page.bounds(for:.cropBox);originalCrops[key.sourceIndex]=original
            page.setBounds(key.crop?.rect ?? original,for:.cropBox)
            try DrawingCodec.apply(key.drawings,to:page)
            for a in page.annotations where DrawingCodec.read(a)?.kind == .note{a.shouldDisplay=false}
            page.rotation = 0
            let bounds = page.bounds(for: .cropBox)
            guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else { throw DocumentError.invalidPDF }
            let scale = 480 / max(bounds.width, bounds.height)
            let size = NSSize(width: ceil(bounds.width * scale), height: ceil(bounds.height * scale))
            let thumbnail = page.thumbnail(of: size, for: .cropBox)
            guard let upright = thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw DocumentError.io("Rendering thumbnail") }
            return ThumbnailImage(try NotePresentation.overlay(Self.orient(upright,degrees:key.rotation),models:key.drawings,crop:bounds,rotation:key.rotation))
        }
        try Task.checkCancellation()
        buffers.removeAll { $0.value == nil }
        buffers.append(PreviewBuffer(document:key.documentID,value:result))
        cache.setObject(result, forKey: key.cacheKey, cost: result.image.bytesPerRow * result.image.height)
        return result
    }
    nonisolated static func orient(_ image: CGImage, degrees: Int) throws -> CGImage {
        let rotation = ((degrees % 360) + 360) % 360
        guard rotation % 90 == 0 else { throw DocumentError.invalidCommand }
        if rotation == 0 { return image }
        let sideways = rotation == 90 || rotation == 270
        let width = sideways ? image.height : image.width, height = sideways ? image.width : image.height
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw DocumentError.io("Allocating thumbnail") }
        context.setFillColor(NSColor.white.cgColor); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: CGFloat(width) / 2, y: CGFloat(height) / 2)
        context.rotate(by: -CGFloat(rotation) * .pi / 180)
        context.draw(image, in: CGRect(x: -CGFloat(image.width) / 2, y: -CGFloat(image.height) / 2, width: CGFloat(image.width), height: CGFloat(image.height)))
        guard let result = context.makeImage() else { throw DocumentError.io("Rotating thumbnail") }
        return result
    }
}

enum ThumbnailLayout{
    static func height(crop:PageRectangle?,rotation:Int)->CGFloat{
        let box=crop?.rect ?? CGRect(x:0,y:0,width:612,height:792)
        guard box.width.isFinite,box.height.isFinite,box.width>0,box.height>0 else{return 194}
        let ratio=rotation%180==0 ? box.height/box.width:box.width/box.height
        return min(480,max(40,150*ratio))
    }
}

struct ThumbnailSidebar: View {
    @ObservedObject var session: DocumentSession
    @State private var focusedPage: UUID?
    @State private var hoveredPageID: UUID?
    @State private var keyboardPageID: UUID?
    @State private var selectionMenuVisible = false
    @State private var rangeVisible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var actionPageID: UUID? { hoveredPageID ?? keyboardPageID }

    private func updateHover(_ id: UUID?, leaving pageID: UUID? = nil) {
        if let pageID, hoveredPageID != pageID { return }
        guard hoveredPageID != id else { return }
        // Moving the mouse explicitly switches back to pointer-driven disclosure.
        if id != nil {
            keyboardPageID = nil
        }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { hoveredPageID = id }
    }
    @State private var dropTarget: PageDropTarget?
    private let cardWidth: CGFloat = 224
    private let sidebarInset: CGFloat = 10
    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Pages", systemImage: "rectangle.stack").font(.headline)
                    Spacer()
                    if !session.selectedPageIDs.isEmpty {
                        Text("\(session.selectedPageIDs.count) selected")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .help(PageRanges.summary(session.selectedPositions))
                    }
                    Button {
                        rangeVisible = false
                        selectionMenuVisible.toggle()
                    } label: { Label("Select", systemImage: "checkmark.square") }
                    .controlSize(.small).help("Select pages by number or pattern")
                    .popover(isPresented: $selectionMenuVisible, arrowEdge: .bottom) { selectionControls }
                }
                if session.document != nil {
                    Text(session.selectedPageIDs.isEmpty ? "Drag pages to reorder" : "Select pages to organize or export")
                        .font(.caption).foregroundStyle(.secondary)
                }
                PageActionStrip(session: session)
            }
            .frame(maxWidth: cardWidth)
            .padding(.horizontal, sidebarInset)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity)
            .disabled(session.document == nil || session.interactionBlocked)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        if let documentID = session.documentID, let snapshot = session.sourceSnapshot {
                            ForEach(Array(session.pages.enumerated()), id: \.element.id) { index, page in
                                VStack(spacing: 6) {
                                    HStack(spacing: 6) {
                                        Toggle("Select Page \(index + 1)", isOn: Binding(get: { session.selectedPageIDs.contains(page.id) }, set: { _ in session.selectPage(page.id, toggle: true, navigate: false) }))
                                            .toggleStyle(.checkbox).labelsHidden().help("Select page without navigating")
                                            .opacity(showsSelectionIndicator(page.id) ? 1 : 0)
                                            .allowsHitTesting(showsSelectionIndicator(page.id))
                                            .accessibilityHidden(!showsSelectionIndicator(page.id))
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("Page \(index + 1)").font(.callout.monospacedDigit())
                                            if let label = page.label, label != "\(index + 1)" {
                                                Text("PDF label: \(label)").font(.caption2).foregroundStyle(.secondary)
                                                    .lineLimit(1).help(label)
                                            }
                                        }
                                        Spacer()
                                        if session.currentPageID == page.id {
                                            Image(systemName: "eye").font(.caption).foregroundStyle(.secondary)
                                                .help("Currently viewing").accessibilityLabel("Currently viewing")
                                        }
                                    }
                                    ThumbnailRow(suspended:session.previewsSuspended,key: ThumbnailKey(documentID: documentID, pageID: page.id, snapshot: session.snapshot(for:page) ?? snapshot, sourceIndex: page.sourceIndex, rotation: page.rotation, drawings:page.drawings,crop:page.crop), number: index + 1, previewHeight:ThumbnailLayout.height(crop:page.crop ?? page.originalCrop,rotation:page.rotation), selected: session.selectedPageIDs.contains(page.id), focused: focusedPage == page.id, beginDrag: { session.beginPageDrag(page.id) }, endDrag: session.endPageDrag, dragHover: { after in
                                        guard let drag = session.pageDrag, !session.interactionBlocked else { dropTarget = nil; return false }
                                        dropTarget = after.flatMap { drag.ids.contains(page.id) ? nil : PageDropTarget(id: page.id, after: $0) }
                                        return true
                                    }, dropToken: { token, after in session.acceptPageDrop(token, target: PageDropTarget(id: page.id, after: after)) }, focusChanged: { value in
                                        if value {
                                            focusedPage = page.id
                                            if NSApp.currentEvent?.type != .leftMouseDown { keyboardPageID = page.id }
                                        } else {
                                            if focusedPage == page.id { focusedPage = nil }
                                            if keyboardPageID == page.id { keyboardPageID = nil }
                                        }
                                    }, showActions: {
                                        hoveredPageID = nil
                                        keyboardPageID = page.id
                                        return PageSelectionMenu(session: session, pageID: page.id).nativeMenu()
                                    }, selectAll: session.selectAllPages, moveFocus: { delta, extend in
                                        let destination = index + delta
                                        if session.pages.indices.contains(destination) {
                                            let id = session.pages[destination].id
                                            hoveredPageID = nil; keyboardPageID = id
                                            focusedPage = id; session.selectPage(id, extend: extend)
                                        }
                                    }) { modifiers in
                                        focusedPage = page.id
                                        session.selectPage(page.id, toggle: modifiers.contains(.command), extend: modifiers.contains(.shift))
                                    }
                                    let showsActions = actionPageID == page.id
                                    Color.clear.frame(height: 34)
                                        .overlay {
                                            if showsActions {
                                                PageActionStrip(session: session, pageID: page.id, pageNumber: index + 1)
                                            }
                                        }
                                        .allowsHitTesting(showsActions)
                                        .accessibilityHidden(!showsActions)
                                }
                                .padding(8)
                                .frame(maxWidth: cardWidth)
                                .background(session.selectedPageIDs.contains(page.id) ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
                                .overlay { if hoveredPageID == page.id { Color.primary.opacity(0.035).allowsHitTesting(false).accessibilityHidden(true) } }
                                .contentShape(Rectangle())
                                .onHover { inside in
                                    if inside { updateHover(page.id) }
                                    else { updateHover(nil, leaving: page.id) }
                                }
                                .onDisappear {
                                    if hoveredPageID == page.id { hoveredPageID = nil }
                                    if keyboardPageID == page.id { keyboardPageID = nil }
                                }
                                .clipShape(RoundedRectangle(cornerRadius: 9))
                                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(focusedPage == page.id ? Color.orange : session.currentPageID == page.id ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: focusedPage == page.id ? 3 : 1))
                                .overlay(alignment: dropTarget?.after == true ? .bottom : .top) {
                                    if dropTarget?.id == page.id { Capsule().fill(Color.accentColor).frame(height: 4).padding(.horizontal, 2).allowsHitTesting(false) }
                                }
                                .contextMenu { PageSelectionMenu(session: session, pageID: page.id) }
                                .frame(maxWidth: .infinity)
                                .id(page.id)
                                .disabled(session.interactionBlocked)
                            }
                        }
                    }.padding(sidebarInset)
                }
                .onHover { if !$0 { updateHover(nil) } }
                .onChange(of: session.currentPageID) { id in
                    // Reorder retains the current ID: do not jump the sidebar.
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
        .onAppear {
            selectionMenuVisible = session.selectionMenuRequested
            rangeVisible = session.selectionRangeRequested
        }
        .onChange(of: session.selectionMenuRequested) { requested in
            if requested {
                rangeVisible = false
                selectionMenuVisible = true
            }
        }
        .onChange(of: session.selectionRangeRequested) { requested in
            if requested { rangeVisible = true; selectionMenuVisible = true }
        }
        .onChange(of: selectionMenuVisible) { visible in
            if !visible {
                session.selectionMenuRequested = false
                session.selectionRangeRequested = false
            }
        }
        .onChange(of: session.pageDrag) { if $0 == nil { dropTarget = nil } }
        .onChange(of: session.revision) { _ in dropTarget = nil }
        .onChange(of: session.documentID) { _ in
            hoveredPageID = nil
            keyboardPageID = nil
        }
    }
    private func showsSelectionIndicator(_ pageID: UUID) -> Bool {
        session.workspaceMode == .organize || !session.selectedPageIDs.isEmpty || actionPageID == pageID
    }

    private var selectionControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("All Pages") { session.selectAllPages(); selectionMenuVisible = false }
            Button("Odd Pages") { session.selectPageParity(odd: true); selectionMenuVisible = false }
            Button("Even Pages") { session.selectPageParity(odd: false); selectionMenuVisible = false }
                .disabled(session.pages.count < 2)
            Button("Page Range…") { rangeVisible = true }
            Button("Invert Selection") { session.invertPageSelection(); selectionMenuVisible = false }
            Button("Clear Selection") { session.clearSelection(); selectionMenuVisible = false }
                .disabled(session.selectedPageIDs.isEmpty)
            if rangeVisible {
                Divider()
                TextField("1–3, 5, 8–10", text: $session.rangeInput)
                    .textFieldStyle(.roundedBorder).accessibilityLabel("Page Range")
                    .onSubmit(applySelectionRange)
                if let error = selectionRangeError {
                    Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                Button("Apply", action: applySelectionRange).disabled(selectionRangeError != nil)
            }
        }.padding(12).frame(width: 232)
    }

    private var selectionRangeError: String? {
        do {
            _ = try PageRanges.parse(session.rangeInput.replacingOccurrences(of: "–", with: "-"), count: session.pages.count)
            return nil
        } catch { return error.localizedDescription }
    }

    private func applySelectionRange() {
        guard selectionRangeError == nil else { return }
        session.applyRange()
        selectionMenuVisible = false
    }
}

private struct ThumbnailActionButtonStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 26, height: 26)
            .background {
                RoundedRectangle(cornerRadius: 5)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.19 : hovered ? 0.09 : 0))
            }
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

struct PageActionStrip: View {
    @ObservedObject var session: DocumentSession
    var pageID: UUID? = nil
    var pageNumber: Int? = nil
    private var ids: Set<UUID> { pageID.map { [$0] } ?? session.selectedPageIDs }
    private var canAct: Bool { session.canAct(on: ids) }
    private var scope: String { pageNumber.map { "Page \($0)" } ?? "Selected Pages" }

    var body: some View {
        HStack(spacing: 2) {
            compactButton("Rotate \(scope) Right 90°", "rotate.right") { rotate(.clockwise) }
            compactButton("Duplicate \(scope)", "plus.square.on.square") { session.duplicateTargetPages(ids) }
            compactButton(pageID == nil ? "Export Selected Pages as One PDF…" : "Export \(scope)…", "square.and.arrow.up") {
                session.beginSelectedExport(extract: false, ids: ids)
            }
            compactButton("Extract \(scope) and Remove", "rectangle.portrait.and.arrow.right") {
                session.beginSelectedExport(extract: true, ids: ids)
            }
            if pageID == nil {
                compactButton("Split PDF into Separate Files…", "scissors", enabled: true) { session.splitPresented = true }
            }
            Group {
                Menu {
                    if let pageID {
                        PageSelectionMenu(session: session, pageID: pageID)
                    } else {
                        Button("Rotate \(scope) Left 90°") { rotate(.counterclockwise) }
                        Button("Move \(scope) Up") { session.movePages(ids, up: true) }.disabled(!session.canMove(ids, up: true))
                        Button("Move \(scope) Down") { session.movePages(ids, up: false) }.disabled(!session.canMove(ids, up: false))
                        Button("Move \(scope) Before…") { session.assemblySheet = .move(ids, false) }
                        Button("Move \(scope) After…") { session.assemblySheet = .move(ids, true) }
                    }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 26, height: 26)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden)
                .frame(width: 26, height: 26)
                .help("More actions for \(scope)").accessibilityLabel("More actions for \(scope)")
            }
            .disabled(!canAct)
            Divider().frame(height: 15).padding(.horizontal, 2)
            compactButton("Delete \(scope)", "trash", destructive: true) { session.requestDeletePages(ids) }
        }
        .font(.system(size: 12, weight: .medium))
        .padding(4)
        .frame(maxWidth: pageID == nil ? .infinity : nil)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.1)).allowsHitTesting(false) }
        .disabled(session.document == nil || session.editingBlocked)
    }

    private func compactButton(_ title: String, _ icon: String, destructive: Bool = false,
                               enabled: Bool? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .foregroundStyle((enabled ?? canAct) ? (destructive ? Color.red : Color.primary) : Color.secondary.opacity(0.5))
        }
        .buttonStyle(ThumbnailActionButtonStyle())
        .help(title).accessibilityLabel(title)
        .disabled(!(enabled ?? canAct))
    }

    private func rotate(_ direction: PageRotationDirection) {
        do { try session.rotatePages(ids, degrees: direction.degrees) } catch { session.presentOperationError(error) }
    }
}

struct PageSelectionMenu: View {
    @ObservedObject var session: DocumentSession
    var pageID: UUID? = nil
    var showsDelete = true
    private var ids: Set<UUID> { pageID.map { [$0] } ?? session.selectedPageIDs }
    private var scope: String { pageID == nil ? "Selected" : "This Page" }
    private struct Action {
        let title: String
        let enabled: Bool
        let perform: () -> Void
    }

    private var sections: [[Action]] {
        let canAct = session.canAct(on: ids)
        let insertion = pageID.map { pageID in
            [
                Action(title: "Insert Before…", enabled: canAct && session.pages.count < 1000) {
                    session.assemblySheet = .insertAt(pageID, false)
                },
                Action(title: "Insert After…", enabled: canAct && session.pages.count < 1000) {
                    session.assemblySheet = .insertAt(pageID, true)
                }
            ]
        } ?? []
        return [
            insertion + [
                Action(title: "Move \(scope) Up", enabled: session.canMove(ids, up: true)) { session.movePages(ids, up: true) },
                Action(title: "Move \(scope) Down", enabled: session.canMove(ids, up: false)) { session.movePages(ids, up: false) },
                Action(title: "Move \(scope) Before…", enabled: canAct) { session.assemblySheet = .move(ids, false) },
                Action(title: "Move \(scope) After…", enabled: canAct) { session.assemblySheet = .move(ids, true) }
            ],
            [
                Action(title: "Rotate \(scope) Right 90°", enabled: canAct) { rotate(.clockwise) },
                Action(title: "Rotate \(scope) Left 90°", enabled: canAct) { rotate(.counterclockwise) },
                Action(title: "Duplicate \(scope)", enabled: canAct) { session.duplicateTargetPages(ids) },
                Action(title: pageID == nil ? "Export Selected Pages as One PDF…" : "Export This Page…", enabled: canAct) { session.beginSelectedExport(extract: false, ids: ids) },
                Action(title: "Extract \(scope) and Remove…", enabled: canAct) { session.beginSelectedExport(extract: true, ids: ids) }
            ]
        ]
    }

    var body: some View {
        ForEach(Array(sections.enumerated()), id: \.offset) { index, actions in
            ForEach(actions, id: \.title) { action in
                Button(action.title, action: action.perform).disabled(!action.enabled)
            }
            if index == 0 || showsDelete { Divider() }
        }
        if showsDelete {
            Button("Delete \(scope)…", role: .destructive) { session.requestDeletePages(ids) }
                .disabled(!session.canAct(on: ids))
        }
    }

    func nativeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for section in sections {
            for action in section {
                menu.addItem(ThumbnailMenuItem(action.title, enabled: action.enabled, perform: action.perform))
            }
            menu.addItem(.separator())
        }
        menu.addItem(ThumbnailMenuItem("Delete \(scope)…", enabled: session.canAct(on: ids)) {
            session.requestDeletePages(ids)
        })
        return menu
    }

    private func rotate(_ direction: PageRotationDirection) {
        do { try session.rotatePages(ids, degrees: direction.degrees) } catch { session.presentOperationError(error) }
    }
}

private final class ThumbnailMenuItem: NSMenuItem {
    private let perform: () -> Void

    init(_ title: String, enabled: Bool, perform: @escaping () -> Void) {
        self.perform = perform
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
        isEnabled = enabled
    }

    required init(coder: NSCoder) { fatalError("Thumbnail menu items are created in code") }
    @objc private func invoke() { perform() }
}

// A native first responder keeps Cmd+A/arrows scoped to a focused preview.
// Text fields and the PDF canvas retain their own standard shortcuts.
private struct PagePreviewButton: NSViewRepresentable {
    let image: ThumbnailImage?
    let number: Int
    let rotation: Int
    let selected: Bool
    let focused: Bool
    let beginDrag: () -> PageDragContext?
    let endDrag: (UUID) -> Void
    let dragHover: (Bool?) -> Bool
    let dropToken: (String, Bool) -> Bool
    let focusChanged: (Bool) -> Void
    let showActions: () -> NSMenu
    let selectAll: () -> Void
    let moveFocus: (Int, Bool) -> Void
    let activate: (NSEvent.ModifierFlags) -> Void
    final class Preview: NSButton {
        static let previews = NSHashTable<Preview>.weakObjects()
        weak var hoveredPreview: Preview?
        var hoveredAfter = false
        var onBeginDrag: (() -> PageDragContext?)?
        var onEndDrag: ((UUID) -> Void)?
        var onDragHover: ((Bool?) -> Bool)?
        var onDropToken: ((String, Bool) -> Bool)?
        var scrollTimer: Timer?
        var onFocus: ((Bool) -> Void)?
        var onShowActions: (() -> NSMenu)?
        var onSelectAll: (() -> Void)?
        var onMove: ((Int, Bool) -> Void)?
        var onActivate: ((NSEvent.ModifierFlags) -> Void)?
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func becomeFirstResponder() -> Bool { onFocus?(true); return true }
        override func resignFirstResponder() -> Bool { onFocus?(false); return true }
        override func mouseDown(with event: NSEvent) {
            guard isEnabled, let window else { return }
            window.makeFirstResponder(self)
            let origin = event.locationInWindow
            var drag: PageDragContext?
            defer {
                scrollTimer?.invalidate(); scrollTimer = nil
                _ = hoveredPreview?.onDragHover?(nil); hoveredPreview = nil
                if let drag { onEndDrag?(drag.token); NSCursor.pop() }
            }
            // Track only a local mouse gesture. No PDF, path, clipboard or
            // system-wide pasteboard is involved, and hover never mutates pages.
            while let next = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown], until: .distantFuture, inMode: .eventTracking, dequeue: true) {
                if next.type == .keyDown {
                    if next.keyCode == 53 { return } // Escape: zero mutation.
                    continue
                }
                let point = next.locationInWindow
                if next.type == .leftMouseUp {
                    if let drag {
                        updateDragHover(point)
                        _ = hoveredPreview?.onDropToken?(drag.token.uuidString, hoveredAfter)
                    } else if bounds.contains(convert(point, from: nil)) { onActivate?(event.modifierFlags) }
                    return
                }
                if drag == nil {
                    if hypot(point.x - origin.x, point.y - origin.y) < 5 { continue }
                    guard let started = onBeginDrag?() else { return }
                    drag = started; NSCursor.closedHand.push(); startEdgeScrolling()
                }
                updateDragHover(point)
            }
        }
        private func updateDragHover(_ point: NSPoint) {
            guard let window else { return }
            let scroll = enclosingScrollView
            if let clip = scroll?.contentView, !clip.bounds.contains(clip.convert(point, from: nil)) {
                _ = hoveredPreview?.onDragHover?(nil); hoveredPreview = nil; return
            }
            let candidates = Self.previews.allObjects.filter {
                $0.window === window && $0.enclosingScrollView === scroll && $0.isEnabled && !$0.visibleRect.isEmpty
            }
            // Resolve against live visible views after every edge-scroll tick;
            // this remains stable with lazy rows and mixed page dimensions.
            let candidate = candidates.min { a,b in
                abs(a.convert(a.bounds, to: nil).midY - point.y) < abs(b.convert(b.bounds, to: nil).midY - point.y)
            }
            guard let candidate else { return }
            let frame = candidate.convert(candidate.bounds, to: nil)
            guard point.x >= frame.minX - 40, point.x <= frame.maxX + 40 else {
                _ = hoveredPreview?.onDragHover?(nil); hoveredPreview = nil; return
            }
            if hoveredPreview !== candidate { _ = hoveredPreview?.onDragHover?(nil) }
            let local = candidate.convert(point, from: nil)
            hoveredAfter = candidate.isFlipped ? local.y > candidate.bounds.midY : local.y < candidate.bounds.midY
            hoveredPreview = candidate.onDragHover?(hoveredAfter) == true ? candidate : nil
        }
        private func startEdgeScrolling() {
            guard let scroll = enclosingScrollView else { return }
            let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self, weak scroll] _ in
                guard let scroll, let window = scroll.window, let document = scroll.documentView else { return }
                let point = scroll.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
                let edge: CGFloat = 36, bounds = scroll.bounds
                guard point.x >= bounds.minX, point.x <= bounds.maxX, point.y >= bounds.minY - edge, point.y <= bounds.maxY + edge else { return }
                var delta: CGFloat = 0
                if point.y < bounds.minY + edge { delta = -18 }
                else if point.y > bounds.maxY - edge { delta = 18 }
                if !scroll.isFlipped { delta = -delta }
                let clip = scroll.contentView
                let y = min(max(clip.bounds.minY + delta, 0), max(0, document.frame.height - clip.bounds.height))
                if y != clip.bounds.minY { clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y)); scroll.reflectScrolledClipView(clip) }
                self?.updateDragHover(window.convertPoint(fromScreen: NSEvent.mouseLocation))
            }
            scrollTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            RunLoop.main.add(timer, forMode: .eventTracking)
        }
        func openActionsMenu() {
            guard isEnabled, let menu = onShowActions?() else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                menu.popUp(positioning: nil, at: NSPoint(x: bounds.midX, y: isFlipped ? bounds.maxY : bounds.minY), in: self)
            }
        }
        @objc func clicked() { onActivate?(NSApp.currentEvent?.modifierFlags ?? []) }
        override func keyDown(with event: NSEvent) {
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "a" { onSelectAll?(); return }
            if event.modifierFlags.contains(.shift), event.specialKey == .f10 { openActionsMenu(); return }
            if event.keyCode == 125 || event.keyCode == 126 { onMove?(event.keyCode == 125 ? 1 : -1, event.modifierFlags.contains(.shift)); return }
            if event.keyCode == 49 || event.keyCode == 36 { onActivate?(event.modifierFlags); return }
            super.keyDown(with: event)
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if window?.firstResponder === self, event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "a" { onSelectAll?(); return true }
            return super.performKeyEquivalent(with:event)
        }
    }
    func makeNSView(context: Context) -> Preview {
        let button = Preview(); Preview.previews.add(button); button.isBordered = false; button.isTransparent = true; button.imagePosition = .imageOnly
        button.imageScaling = .scaleProportionallyUpOrDown; button.focusRingType = .exterior
        button.target = button; button.action = #selector(Preview.clicked)
        return button
    }
    func updateNSView(_ button: Preview, context: Context) {
        button.isEnabled = context.environment.isEnabled
        button.onDragHover = dragHover; button.onDropToken = dropToken
        button.onBeginDrag = beginDrag; button.onEndDrag = endDrag
        button.onShowActions = showActions
        button.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Show actions for Page \(number)") { [weak button] in
                guard let button else { return false }
                button.openActionsMenu()
                return true
            }
        ])
        button.onFocus = focusChanged; button.onSelectAll = selectAll; button.onMove = moveFocus; button.onActivate = activate
        button.image = nil // SwiftUI draws the preview; native overlay owns keyboard focus.
        button.setAccessibilityLabel("Open Page \(number), rotation \(rotation) degrees")
        button.setAccessibilityValue(selected ? "Selected" : "Not selected")
        button.toolTip = "Open page; Command-click toggles selection; Shift-click selects a range. Drag to reorder; selected thumbnails move as a group. Arrows navigate; Command-A selects all pages. Shift-F10 shows this page’s actions."
        button.setAccessibilityHelp("Use Show actions to reveal tools for this page only.")
        if focused, button.window?.firstResponder !== button {
            DispatchQueue.main.async { [weak button] in if let button { button.window?.makeFirstResponder(button) } }
        }
    }
}

private struct ThumbnailRow: View {
    let suspended: Bool
    let key: ThumbnailKey
    let number: Int
    let previewHeight:CGFloat
    let selected: Bool
    let focused: Bool
    let beginDrag: () -> PageDragContext?
    let endDrag: (UUID) -> Void
    let dragHover: (Bool?) -> Bool
    let dropToken: (String, Bool) -> Bool
    let focusChanged: (Bool) -> Void
    let showActions: () -> NSMenu
    let selectAll: () -> Void
    let moveFocus: (Int, Bool) -> Void
    let navigate: (NSEvent.ModifierFlags) -> Void
    @State private var image: ThumbnailImage?
    @State private var failed = false
    var body: some View {
        ZStack {
            if let image {
                Image(decorative:image.image,scale:2).resizable().aspectRatio(contentMode:.fit)
                    .background(Color.white).shadow(radius:2).allowsHitTesting(false)
            } else if suspended { Color.clear }
            else if failed { Text("Preview unavailable").font(.caption2) }
            else { ProgressView().controlSize(.small) }
            PagePreviewButton(image:image, number:number, rotation:key.rotation, selected:selected, focused:focused, beginDrag:beginDrag, endDrag:endDrag, dragHover:dragHover, dropToken:dropToken,
                              focusChanged:focusChanged, showActions:showActions, selectAll:selectAll, moveFocus:moveFocus, activate:navigate)
        }.frame(width:150,height:previewHeight) // Loading/cache invalidation must never collapse a lazy row.
            .onDisappear { image = nil }
            .task(id: suspended ? nil : key) {
                image = nil; failed = false
                guard !suspended else { return }
                do { let rendered = try await ThumbnailRenderer.shared.render(key); try Task.checkCancellation(); image = rendered }
                catch is CancellationError {} catch { if !Task.isCancelled { failed = true } }
            }
    }
}
