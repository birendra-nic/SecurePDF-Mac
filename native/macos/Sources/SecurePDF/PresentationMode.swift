import AppKit
import SwiftUI
import PDFKit

private final class PresentationPDFView: PDFView {
    // Presentation is deliberately read only, including foreign form widgets,
    // annotation links/actions and PDFKit context menus.
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func keyDown(with event: NSEvent) {}
    override func copy(_ sender: Any?) {}
    override func menu(for event: NSEvent) -> NSMenu? { nil }
}

/// Presentation has its own read-only viewport. It never changes workspace zoom,
/// page selection, annotations, search, history or the document's bytes.
@MainActor final class PDFPresentationController: NSObject, ObservableObject, NSWindowDelegate {
    let pdfView: PDFView = PresentationPDFView()
    private(set) var window: NSWindow?
    private weak var session: DocumentSession?
    private var monitor: Any?
    private var hideTask: Task<Void, Never>?
    enum Phase { case windowed, entering, presenting, exiting, closed }
    @Published private(set) var phase: Phase = .windowed
    @Published private(set) var fullScreenIssue: String?
    private var exitRequested = false
    private var quitAfterExit = false
    private var refreshScheduled = false
    private var keyboardControls = false
    @Published private(set) var controlsVisible = true
    @Published private(set) var pageNumber = 1
    @Published private(set) var zoomPercent = 100
    @Published var keepControlsVisible = false { didSet { reveal() } }
    private var overControls = false
    var isTransitioning: Bool { phase == .entering || phase == .exiting }
    var totalPages: Int { pdfView.document?.pageCount ?? 0 }
    var canPrevious: Bool { pageNumber > 1 }
    var canNext: Bool { pageNumber < totalPages }
    var canZoomIn: Bool { pdfView.canZoomIn }
    var canZoomOut: Bool { pdfView.canZoomOut }
    init(session: DocumentSession) {
        self.session = session
        super.init()
        pdfView.document = session.document
        pdfView.displayMode = .singlePage
        pdfView.displayDirection = .horizontal
        pdfView.displaysPageBreaks = false
        pdfView.backgroundColor = .black
        pdfView.minScaleFactor = 0.1; pdfView.maxScaleFactor = 8
        pdfView.autoScales = true
        NotificationCenter.default.addObserver(self, selector: #selector(viewChanged), name: .PDFViewPageChanged, object: pdfView)
        NotificationCenter.default.addObserver(self, selector: #selector(viewChanged), name: .PDFViewScaleChanged, object: pdfView)
    }
    deinit {
        hideTask?.cancel()
        if let monitor { NSEvent.removeMonitor(monitor) }
        NotificationCenter.default.removeObserver(self)
    }
    func show(fullScreen: Bool = true) {
        guard window == nil, let session, let page = session.pdfView.currentPage ?? session.document?.page(at: 0) else { return }
        let screen = session.documentWindow?.screen ?? NSScreen.main
        let frame = screen?.visibleFrame ?? NSRect(x:0,y:0,width:1000,height:700)
        let w = NSWindow(contentRect: frame.insetBy(dx:40,dy:40), styleMask:[.titled,.closable,.resizable,.miniaturizable,.fullSizeContentView],backing:.buffered,defer:false)
        w.isReleasedWhenClosed = false
        w.title = "Presentation — \(session.name)"
        w.titleVisibility = .hidden; w.titlebarAppearsTransparent = true
        w.backgroundColor = .black
        w.collectionBehavior = [.fullScreenPrimary]
        // A presentation must never join an editor's native tab group/Space.
        w.tabbingMode = .disallowed
        w.delegate = self
        w.acceptsMouseMovedEvents = true
        w.contentView = NSHostingView(rootView: PresentationView(controller:self))
        window = w
        w.makeKeyAndOrderFront(nil)
        pdfView.go(to:page); refresh()
        monitor = NSEvent.addLocalMonitorForEvents(matching:[.mouseMoved,.leftMouseDown,.rightMouseDown,.scrollWheel,.keyDown]) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if event.type == .keyDown { return self.handleKey(event) ? nil : event }
            if event.type == .mouseMoved { self.keyboardControls = false }
            self.reveal()
            return event
        }
        reveal()
        if fullScreen { enterFullScreen() }
    }
    func enterFullScreen() {
        guard let window,phase == .windowed,!exitRequested else {return}
        phase = .entering;fullScreenIssue=nil
        // Finish the originating menu event/window layout before requesting a
        // new fullscreen Space. Repeated entry requests cannot toggle it off.
        DispatchQueue.main.async { [weak self,weak window] in
            guard let self,let window,self.window === window,self.phase == .entering else {return}
            window.toggleFullScreen(nil)
        }
    }
    @objc private func viewChanged() {
        // PDFKit can notify while SwiftUI is laying out its representable.
        guard !refreshScheduled else {return}
        refreshScheduled=true
        DispatchQueue.main.async { [weak self] in
            guard let self else {return}
            self.refreshScheduled=false;self.refresh()
        }
    }
    private func refresh() {
        if let page=pdfView.currentPage, let document=pdfView.document {
            let index=document.index(for:page)
            if index != NSNotFound,pageNumber != index+1 { pageNumber=index+1 }
        }
        let scale=pdfView.scaleFactor
        if scale.isFinite,scale>0 {
            let percent=Int((scale*100).rounded())
            if zoomPercent != percent {zoomPercent=percent}
        }
    }
    func navigate(forward: Bool) {
        guard forward ? canNext : canPrevious else { reveal();return }
        if let page=pdfView.document?.page(at:pageNumber-1+(forward ? 1 : -1)) { pdfView.go(to:page) }
        refresh();reveal()
    }
    func zoom(increase: Bool) {
        guard increase ? canZoomIn : canZoomOut else { return }
        pdfView.autoScales=false
        if increase { pdfView.zoomIn(nil) } else { pdfView.zoomOut(nil) }
        refresh();reveal()
    }
    func actualSize() { pdfView.autoScales=false;pdfView.scaleFactor=1;refresh();reveal() }
    func fitPage() { pdfView.autoScales=true;pdfView.layoutDocumentView();refresh();reveal() }
    func controlsHovered(_ value:Bool) { overControls=value;reveal() }
    func reveal() {
        if !controlsVisible { controlsVisible=true }
        hideTask?.cancel()
        guard !keepControlsVisible,!overControls,!keyboardControls,!NSWorkspace.shared.isVoiceOverEnabled else { return }
        hideTask=Task { [weak self] in
            do { try await Task.sleep(nanoseconds:3_000_000_000) } catch {return}
            guard let self,!Task.isCancelled else {return}
            self.controlsVisible=false
        }
    }
    @discardableResult func handleKey(_ event:NSEvent)->Bool {
        let modifiers=event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key=event.charactersIgnoringModifiers ?? ""
        if event.isARepeat && (event.keyCode == 53 || (modifiers.contains(.command) && ["w","q"].contains(key.lowercased()))) { return true }
        if modifiers.contains(.command) {
            switch key.lowercased() {
            case "w": exit();return true
            case "q":
                quitAfterExit=true;exit();return true
            case "+","=": zoom(increase:true);return true
            case "-": zoom(increase:false);return true
            case "0": fitPage();return true
            case "1": actualSize();return true
            default:return false
            }
        }
        guard !modifiers.contains(.control),!modifiers.contains(.option) else { reveal();return false }
        switch event.keyCode {
        case 53:exit();return true
        case 48:keyboardControls=true;reveal();return false
        case 123,126,116:navigate(forward:false);return true
        case 124,125,121:navigate(forward:true);return true
        case 49 where !keyboardControls:navigate(forward:!modifiers.contains(.shift));return true
        case 115:if let page=pdfView.document?.page(at:0){pdfView.go(to:page)};refresh();reveal();return true
        case 119:if let page=pdfView.document?.page(at:totalPages-1){pdfView.go(to:page)};refresh();reveal();return true
        default:reveal();return false
        }
    }
    func exit() {
        guard phase != .closed,phase != .exiting else {return}
        exitRequested=true;hideTask?.cancel()
        // AppKit must finish its current animation before another toggle/close.
        if phase == .entering {return}
        if window?.styleMask.contains(.fullScreen) == true {
            phase = .exiting;window?.toggleFullScreen(nil)
        } else { window?.close() }
    }
    private func owns(_ notification:Notification)->Bool { (notification.object as? NSWindow) === window && window != nil }
    func windowWillEnterFullScreen(_ notification:Notification) {
        guard owns(notification),phase != .closed else {return}
        phase = .entering
    }
    func windowDidEnterFullScreen(_ notification:Notification) {
        guard owns(notification),phase == .entering else {return}
        phase = .presenting;fullScreenIssue=nil;reveal()
        if exitRequested {exit()}
    }
    func windowWillExitFullScreen(_ notification:Notification) {
        guard owns(notification),phase == .presenting else {return}
        phase = .exiting
    }
    func windowDidExitFullScreen(_ notification:Notification) {
        guard owns(notification),phase == .exiting else {return}
        window?.close()
    }
    func windowDidFailToEnterFullScreen(_ window:NSWindow) {
        guard self.window === window,phase == .entering else {return}
        phase = .windowed
        if exitRequested {window.close()}
        else {fullScreenIssue="macOS could not enter fullscreen. Your presentation is still open.";keepControlsVisible=true}
    }
    func windowDidFailToExitFullScreen(_ window:NSWindow) {
        guard self.window === window,phase == .exiting else {return}
        phase = .presenting;exitRequested=false
        fullScreenIssue="macOS could not leave fullscreen. Try Exit again.";keepControlsVisible=true
    }
    func windowWillClose(_ notification:Notification) {
        guard owns(notification),phase != .closed else {return}
        phase = .closed
        hideTask?.cancel()
        if let monitor {NSEvent.removeMonitor(monitor);self.monitor=nil}
        pdfView.document=nil
        session?.presentationEnded(self)
        session?.documentWindow?.makeKeyAndOrderFront(nil)
        window=nil
        if quitAfterExit { DispatchQueue.main.async { NSApp.terminate(nil) } }
    }
    func windowDidBecomeKey(_ notification:Notification) {reveal()}
}

private struct PresentationPDFCanvas:NSViewRepresentable {
    let controller:PDFPresentationController
    func makeNSView(context:Context)->PDFView {controller.pdfView}
    func updateNSView(_ view:PDFView,context:Context) {}
}
private struct PresentationView:View {
    @ObservedObject var controller:PDFPresentationController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body:some View {
        ZStack(alignment:.bottom) {
            Color.black
            PresentationPDFCanvas(controller:controller).accessibilityLabel("Presentation PDF · Read only")
            if let issue=controller.fullScreenIssue {
                VStack {
                    HStack {
                        Text(issue).font(.callout)
                        if controller.phase == .windowed {Button("Try Fullscreen Again",action:controller.enterFullScreen)}
                        Button("Exit",action:controller.exit)
                    }.padding().background(.regularMaterial,in:RoundedRectangle(cornerRadius:10))
                    Spacer()
                }.padding(20)
            }
            HStack(spacing:14) {
                Button {controller.navigate(forward:false)} label:{Image(systemName:"chevron.left")}
                    .disabled(!controller.canPrevious).help("Previous page (← / Page Up)").accessibilityLabel("Previous Page")
                Text("Page \(controller.pageNumber) of \(controller.totalPages)").monospacedDigit().fixedSize()
                    .accessibilityLabel("Page \(controller.pageNumber) of \(controller.totalPages)")
                Button {controller.navigate(forward:true)} label:{Image(systemName:"chevron.right")}
                    .disabled(!controller.canNext).help("Next page (→ / Space / Page Down)").accessibilityLabel("Next Page")
                Divider().frame(height:18)
                Button {controller.zoom(increase:false)} label:{Image(systemName:"minus.magnifyingglass")}
                    .disabled(!controller.canZoomOut).help("Zoom out (⌘−)").accessibilityLabel("Zoom Out")
                Text("\(controller.zoomPercent)%").monospacedDigit().frame(minWidth:46).accessibilityLabel("Zoom \(controller.zoomPercent) percent")
                Button {controller.zoom(increase:true)} label:{Image(systemName:"plus.magnifyingglass")}
                    .disabled(!controller.canZoomIn).help("Zoom in (⌘+)").accessibilityLabel("Zoom In")
                Button("Fit") {controller.fitPage()}.help("Fit the entire page (⌘0)").accessibilityLabel("Fit Page")
                Divider().frame(height:18)
                Toggle(isOn:$controller.keepControlsVisible) {Image(systemName:controller.keepControlsVisible ? "pin.fill":"pin")}
                    .toggleStyle(.button).help("Keep presentation controls visible").accessibilityLabel("Keep Controls Visible")
                Button("Exit") {controller.exit()}.help("Exit presentation (Escape or ⌘W)").accessibilityLabel("Exit Presentation")
            }
            .controlSize(.regular).buttonStyle(.borderless).padding(.horizontal,16).padding(.vertical,12)
            .background(.regularMaterial,in:RoundedRectangle(cornerRadius:14))
            .overlay(RoundedRectangle(cornerRadius:14).stroke(.white.opacity(0.15)))
            .onHover(perform:controller.controlsHovered)
            .opacity(controller.controlsVisible ? 1:0)
            .allowsHitTesting(controller.controlsVisible)
            .accessibilityHidden(!controller.controlsVisible)
            .animation(reduceMotion ? nil:.easeOut(duration:0.15),value:controller.controlsVisible)
            .padding(.bottom,24)
        }.preferredColorScheme(.dark).ignoresSafeArea()
    }
}

extension DocumentSession {
    var canPresentDocument:Bool { document != nil && !interactionBlocked }
    func startPresentation() {
        guard canPresentDocument else { return }
        stopExistingTextMode();drawingController?.cancelGesture()
        let controller=PDFPresentationController(session:self)
        presentationController=controller
        controller.show()
    }
    func presentationEnded(_ controller:PDFPresentationController) {
        if presentationController === controller {presentationController=nil}
    }
}
