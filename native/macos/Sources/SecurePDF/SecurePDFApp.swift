import SwiftUI
import PDFKit
import UniformTypeIdentifiers

enum WorkspaceMode: String, CaseIterable, Identifiable {
    case view = "View", annotate = "Annotate", organize = "Organize"
    var id: Self { self }
}

enum AnnotationPanel {
    case markup, placement, drawing
}

final class WorkspacePDFView: PDFView {
    var permitsCopy=true
    var logicalCopy: (() -> String?)?
    override func copy(_ sender: Any?) {
        guard permitsCopy else { NSSound.beep(); return }
        if let text = logicalCopy?() {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        } else { super.copy(sender) }
    }
    var userInteracted: (() -> Void)?
    override func mouseDown(with event: NSEvent) { userInteracted?(); super.mouseDown(with:event) }
    override func scrollWheel(with event: NSEvent) { userInteracted?(); super.scrollWheel(with:event) }
    override func keyDown(with event: NSEvent) { userInteracted?(); super.keyDown(with:event) }
}

struct PDFCanvas: NSViewRepresentable {
    let session: DocumentSession
    func makeNSView(context: Context) -> NSView { let host=DrawingCanvasHost(pdfView:session.pdfView);session.drawingController?.refreshOverlay();return host }
    func updateNSView(_ view: NSView, context: Context) {(view as? DrawingCanvasHost)?.bindViewportObservers();session.drawingController?.refreshOverlay()}
}
struct DocumentWorkspace: View {
    @ObservedObject var session: DocumentSession
    var nativeHosted=false
    @State private var query = ""
    @State private var workspaceWidth: CGFloat = 760
    @State private var settingsVisible = false
    @State private var settingsPanel: AnnotationPanel = .markup

    private var inspectorFits: Bool {
        workspaceWidth >= (session.sidebarVisible ? 934 : 662)
    }
    var body: some View {
        VStack(spacing: 0) {
            workspaceToolbar
            Divider()
            HSplitView {
                if session.sidebarVisible {
                    // HSplitView can start at the maximum width in a wide window.
                    // Cap it at the compact width while leaving room for the action strip.
                    ThumbnailSidebar(session: session)
                        .frame(minWidth: 250, idealWidth: 270, maxWidth: 270)
                }
                VStack(spacing: 0) {
                    if session.findVisible {
                        HStack(spacing: 10) {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            PDFFindField(text: $query, focusRequest: session.findFocusRequest,
                                         submit: session.search, close: session.hideFind)
                            Button("Find") { session.search(query) }
                                .help("Search this PDF").disabled(query.isEmpty)
                            Text("\(session.matches.count) matches").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            Button(action: session.previousMatch) { Image(systemName: "chevron.up") }
                                .disabled(session.matches.isEmpty).help("Previous match (⇧⌘G)").accessibilityLabel("Previous Match")
                            Button(action: session.nextMatch) { Image(systemName: "chevron.down") }
                                .disabled(session.matches.isEmpty).help("Next match (⌘G)").accessibilityLabel("Next Match")
                            Button("Done") { session.hideFind() }.help("Close Find (Esc)")
                        }
                        .padding(8).background(.bar)
                        .onExitCommand { session.hideFind() }
                        Divider()
                    }
                    if session.existingTextClickMode {
                        HStack {
                            Label("Edit Existing Text", systemImage: "text.cursor").font(.callout.weight(.medium))
                            Text("Hover text · Click to verify and edit").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Done", action: session.stopExistingTextMode).help("Exit existing text editing (Escape)")
                        }.padding(8).background(.bar)
                    }
                    PDFCanvas(session: session).accessibilityLabel("PDF document")
                }.frame(minWidth: 420)
                if session.inspectorVisible && inspectorFits { InspectorPanel(session: session) }
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                if session.busy {
                    HStack {
                        Text(session.jobTitle).font(.caption)
                        ProgressView(value: session.progress).frame(maxWidth: 240)
                        Button("Cancel", action: session.cancel).keyboardShortcut(".", modifiers: .command).help("Cancel the current job (⌘.)")
                    }.accessibilityElement(children: .contain).accessibilityLabel("Current processing job")
                }
                HStack {
                    Label("Offline · Private", systemImage: "lock.shield").font(.caption).foregroundStyle(.secondary)
                        .help("Processing stays on this Mac. Edits use a working copy.")
                    if let review=session.outputReviewContext,session.document != nil {
                        Label(review.kind.rawValue,systemImage:"checkmark.seal").font(.caption)
                            .help("Reviewing a separate output PDF. The original document remains in its own tab; edits and Undo are independent.")
                    }
                    Text(session.message).font(.caption).textSelection(.enabled).lineLimit(2)
                    if !session.recoveryStatus.isEmpty {
                        Text(session.recoveryStatus).font(.caption).foregroundStyle(.secondary).lineLimit(2).help(session.recoveryStatus)
                        if session.recoveryRetryAvailable {
                            Button("Retry", action: session.retryRecovery).controlSize(.small)
                                .disabled(session.interactionBlocked).help("Retry saving a private recovery copy")
                                .accessibilityLabel("Retry recovery checkpoint")
                        }
                    }
                    Spacer(minLength: 8)
                    if let output=session.latestPDFOutput {
                        Button("Review Output") {session.reviewPDFOutput(output.url,kind:output.kind)}
                            .controlSize(.small)
                            .help("Open the saved PDF in a new review tab").disabled(session.interactionBlocked)
                    }
                    if session.document != nil { Text("\(session.pagePositionLabel) · \(session.zoomLabel)").font(.caption.monospacedDigit()).foregroundStyle(.secondary).help("Current viewed page and total page count") }
                }
            }.padding(10)
        }
        .frame(minWidth: 760, minHeight: 640)
        .navigationTitle(session.name)
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { workspaceWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { workspaceWidth = $0 }
            }
        }
        .onChange(of: session.workspaceMode) { mode in
            if mode != .annotate { settingsVisible = false }
        }
        .onChange(of: session.interactionBlocked) { blocked in
            if blocked { settingsVisible = false }
        }
        .onChange(of: session.documentID) { _ in query = ""; session.findVisible = false }
        .confirmationDialog("Create PDF From", isPresented: $session.creationChooserVisible) {
            PDFCreationCommands(session: session, shortcutEnabled: false)
        }
        .sheet(item:$session.placementEditor){draft in PlacementEditor(session:session,draft:draft)}
        .sheet(item:$session.noteEditor){draft in NoteEditorSheet(session:session,draft:draft)}
        .sheet(item:$session.decorationEditor){draft in DecorationSheet(session:session,draft:draft)}
        .sheet(item:$session.cropEditor){draft in CropPagesSheet(session:session,draft:draft)}
        .toolbar {
          if !nativeHosted {
            Button { session.sidebarVisible.toggle() } label: { Label("Pages Sidebar", systemImage: "sidebar.left") }
                .help(session.sidebarVisible ? "Hide Pages Sidebar (⌥⌘S)" : "Show Pages Sidebar (⌥⌘S)")
                .accessibilityLabel(session.sidebarVisible ? "Hide Pages Sidebar" : "Show Pages Sidebar")
            Button(action: session.openPanel) { WorkspaceActionLabel(title:"Open",symbol:"folder") }.disabled(session.interactionBlocked).help("Open a PDF from this Mac (⌘O)").accessibilityLabel("Open PDF")
            Button { session.save() } label: { WorkspaceActionLabel(title:"Save Copy…",symbol:"square.and.arrow.down") }
                .disabled(!session.canSaveCopy)
                .help("Save the current working PDF as a separate copy (⌘S). Choose a destination; the original stays protected.")
                .accessibilityLabel("Save PDF Copy")
            Button(action: session.showFind) { Label("Find", systemImage: "magnifyingglass") }
                .help("Find in PDF (⌘F)").disabled(session.document == nil || session.interactionBlocked)
            Menu {
                Button("Save As…") { session.save() }.disabled(session.document == nil || session.interactionBlocked)
                Divider()
                WorkspaceExportCommands(session: session)
            } label: { WorkspaceActionLabel(title:"Export",symbol:"square.and.arrow.up") }
            .help("Save a PDF copy or export to another format").disabled(session.document == nil || session.interactionBlocked)
            Button { session.inspectorVisible.toggle() } label: { Label("Document Information", systemImage: "info.circle") }
                .help(session.inspectorVisible ? "Hide Document Information (⌥⌘I)" : "Show Document Information (⌥⌘I)")
                .accessibilityLabel(session.inspectorVisible ? "Hide Document Information" : "Show Document Information")
                .popover(isPresented: Binding(
                    get: { session.inspectorVisible && !inspectorFits },
                    set: { if !$0 && !inspectorFits { session.inspectorVisible = false } }
                )) {
                    InspectorPanel(session: session).frame(width: 300, height: 440)
                }
          }
        }
        .sheet(isPresented:$session.officeCreatePresented,onDismiss:{if let url=session.createdOfficePDF{session.createdOfficePDF=nil;session.open(url)}}){OfficeCreateSheet(session:session)}
        .sheet(isPresented:$session.textCreatePresented,onDismiss:{if let url=session.createdTextPDF{session.createdTextPDF=nil;session.open(url)}}){TextCreateSheet(session:session)}
        .sheet(isPresented:$session.imageCreatePresented,onDismiss:{if let url=session.createdImagePDF{session.createdImagePDF=nil;session.open(url)}}){ImageCreateSheet(session:session)}
        .sheet(item:$session.assemblySheet) { mode in AssemblyWorkspaceSheet(session:session,mode:mode) }
        .sheet(isPresented: $session.ocrPresented, onDismiss: {
            if let url = session.createdOCRPDF { session.createdOCRPDF = nil; session.reviewPDFOutput(url,kind:.searchable) }
        }) { OCRSheet(session: session) }
        .sheet(isPresented: $session.xlsxExportPresented) { XLSXExportSheet(session: session) }
        .sheet(isPresented: $session.pptxExportPresented) { PPTXExportSheet(session: session) }
        .sheet(isPresented: $session.docxExportPresented) { DOCXExportSheet(session: session) }
        .sheet(isPresented: $session.rtfExportPresented) { DOCXExportSheet(session: session, exportingRTF: true) }
        .sheet(isPresented: $session.pageExportPresented) { PageExportSheet(session: session, initialFormat: session.pageExportFormat) }
        .sheet(isPresented: $session.compressionPresented) { CompressionSheet(session: session) }
        .sheet(isPresented: $session.redactionPresented) { RedactionSheet(session: session) }
        .sheet(isPresented:$session.splitPresented){SplitExtractSheet(session:session,extracting:false)}
        .sheet(isPresented:$session.extractPresented){SplitExtractSheet(session:session,extracting:true)}
        .sheet(isPresented:Binding(get:{session.operationError != nil},set:{if !$0{session.dismissOperationGuidance()}})) {
            OperationGuidanceView(session:session,issue:session.operationGuidance ?? .legacy(session.operationError ?? ""))
        }
        .sheet(isPresented:$session.textSupportPresented) { TextEditingSupportView(session:session) }
        .sheet(item: $session.existingTextDraft) { ExistingTextSheet(session: session, draft: $0) }
        .sheet(isPresented: $session.recoveryPresented) { RecoverySheet(session: session) }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard !providers.isEmpty else{return false}
            Task { @MainActor in
                var urls:[URL]=[]
                for provider in providers {
                    let url:URL?=await withCheckedContinuation { continuation in
                        _ = provider.loadObject(ofClass:URL.self) {url,_ in continuation.resume(returning:url)}
                    }
                    if let url,url.isFileURL,url.pathExtension.lowercased()=="pdf" {urls.append(url)}
                }
                session.openDocuments(urls)
            }
            return true
        }
        .onOpenURL { session.open($0) }
    }
    private var workspaceToolbar: some View {
        HStack(spacing: 12) {
            WorkspaceModeSelector(session:session,compact:workspaceWidth < 1040)

            toolbarDivider

            ViewThatFits(in: .horizontal) {
                modeTools(expanded: true).fixedSize(horizontal: true, vertical: false)
                modeTools(expanded: false).fixedSize(horizontal: true, vertical: false)
                overflowMenu
            }
            Spacer(minLength: 0)
        }
        .controlSize(.regular)
        .padding(.horizontal, 12)
        .frame(height: 50)
        .buttonStyle(.borderless)
        .menuStyle(.borderlessButton)
        .background(.bar)
    }

    private var toolbarDivider: some View {
        Divider().frame(height: 20).accessibilityHidden(true)
    }

    @ViewBuilder private func modeTools(expanded: Bool) -> some View {
        HStack(spacing: 12) {
            switch session.workspaceMode {
            case .view: viewToolbar(expanded: expanded)
            case .annotate: annotationToolbar(expanded: expanded)
            case .organize: organizeToolbar(expanded: expanded)
            }
            overflowMenu
        }
    }

    private func viewToolbar(expanded: Bool) -> some View {
        HStack(spacing:10) {
            WorkspaceControlGroup {
                navigationButton(forward:false)
                Text(session.document == nil ? "No PDF" : expanded ? "Page \(session.currentPage) of \(session.pages.count)" : "\(session.currentPage) / \(session.pages.count)")
                    .font(.system(size:12,weight:.medium).monospacedDigit())
                    .foregroundStyle(session.document == nil ? .secondary:.primary)
                    .fixedSize().accessibilityLabel(session.pagePositionLabel)
                navigationButton(forward:true)
            }.labelStyle(.iconOnly)
            WorkspaceControlGroup {
                ZoomToolbarControls(session:session,showsFitWidth:expanded).labelStyle(.iconOnly)
            }
        }
    }

    private func navigationButton(forward: Bool) -> some View {
        let title = forward ? "Next Page" : "Previous Page"
        return Button { session.navigatePage(forward: forward) } label: {
            Label(title, systemImage: forward ? "chevron.right" : "chevron.left")
        }
        .help(title).accessibilityLabel(title)
        .disabled(!session.canNavigatePage(forward: forward))
    }

    private var canEdit: Bool { session.document != nil && !session.editingBlocked }

    private func annotationToolbar(expanded: Bool) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                Button(action: session.beginExistingText) {
                    if expanded {WorkspaceActionLabel(title:"Edit Text",symbol:"text.cursor")}
                    else {Image(systemName:"text.cursor")}
                }
                    .help(session.textEditingCapability.explanation)
                    .accessibilityLabel("Edit Existing Text").disabled(!session.textEditingCapability.canStart)
                    .tint(session.existingTextClickMode ? .accentColor : nil)
                Button { session.textSupportPresented=true } label: { Image(systemName:"info.circle") }
                    .help("Text Editing Support: check the local engine and learn which targets can be edited")
                    .accessibilityLabel("Text Editing Support")
                    .disabled(session.interactionBlocked)
                toolButton(.select, title: "Select Annotations")
                Text(session.existingTextClickMode ? "Edit Text" : session.drawingTool.title).font(.caption)
                    .foregroundStyle(.secondary).accessibilityLabel("Active tool: \(session.existingTextClickMode ? "Edit Existing Text" : session.drawingTool.title)")
            }
            toolbarDivider
            HStack(spacing: 6) {
                markupButton(.highlight)
                if expanded {
                    Menu {markupButton(.underline);markupButton(.strikeout)} label:{WorkspaceActionLabel(title:"Markup",symbol:"highlighter")}
                        .help("Underline or strike out selected text")
                }
            }
            if expanded {
                toolbarDivider
                Menu {annotationInsertCommands} label:{WorkspaceActionLabel(title:"Insert",symbol:"plus.circle")}
                    .help("Add text, a note, an image or a visual signature")
            }
            HStack(spacing: 6) {
                toolButton(.ink, title: "Draw Freehand")
                if expanded {Menu {shapeCommands} label:{WorkspaceActionLabel(title:"Shapes",symbol:"square.on.circle")}.help("Draw a rectangle, ellipse, line or arrow")}
            }
        }.labelStyle(.iconOnly)
    }

    private func organizeToolbar(expanded: Bool) -> some View {
        HStack(spacing: 12) {
            HStack(spacing: 6) {
                selectPagesButton
                Text("\(session.selectedPageIDs.count) selected")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if expanded {
                toolbarDivider
                HStack(spacing: 6) {
                    Menu {pageInsertCommands} label:{WorkspaceActionLabel(title:"Insert",symbol:"plus.rectangle.on.rectangle")}
                        .help("Insert pages from another PDF or add a blank page").accessibilityLabel("Insert Pages")
                    Menu {rotationCommands} label:{WorkspaceActionLabel(title:"Rotate",symbol:"rotate.right")}
                        .help("Rotate the current viewed page").accessibilityLabel("Rotate Current Page")
                        .disabled(!session.canRotateCurrentPage)
                }
                toolbarDivider
                HStack(spacing: 6) { extractButton; splitButton }
            }
            toolbarDivider
            deletePagesButton.labelStyle(.iconOnly)
        }
    }

    private var overflowMenu: some View {
        Menu {
            switch session.workspaceMode {
            case .view:
                navigationButton(forward: false)
                navigationButton(forward: true)
                Divider()
                Button("Zoom Out", action: session.zoomOut).disabled(!session.canZoomOut)
                Button("Zoom In", action: session.zoomIn).disabled(!session.canZoomIn)
                ZoomPresetCommands(session: session)
            case .annotate:
                Button("Edit Existing Text…", action: session.beginExistingText)
                    .disabled(!session.textEditingCapability.canStart)
                Button("Text Editing Support…") { session.textSupportPresented=true }.disabled(session.interactionBlocked)
                toolButton(.read, title: "Select Text")
                toolButton(.select, title: "Select Annotations")
                Divider()
                markupButton(.highlight)
                markupButton(.underline)
                markupButton(.strikeout)
                Divider()
                Menu("Insert") { annotationInsertCommands }
                toolButton(.ink, title: "Draw Freehand")
                Menu("Shapes") { shapeCommands }
                Button("Annotation Settings…") { showAnnotationSettings() }
                    .disabled(!canEdit)
            case .organize:
                selectPagesButton
                Menu {pageInsertCommands} label:{WorkspaceActionLabel(title:"Insert",symbol:"plus.rectangle.on.rectangle")}
                        .help("Insert pages from another PDF or add a blank page").accessibilityLabel("Insert Pages")
                Menu {rotationCommands} label:{WorkspaceActionLabel(title:"Rotate",symbol:"rotate.right")}
                        .help("Rotate the current viewed page").accessibilityLabel("Rotate Current Page")
                    .disabled(!session.canRotateCurrentPage)
                Button("Crop Pages…") { session.beginCrop() }.disabled(!canEdit)
                Divider()
                extractButton
                splitButton
                Menu("Selected Page Actions") { PageSelectionMenu(session: session, showsDelete: false) }
                    .disabled(!session.canUseSelection)
                Divider()
                deletePagesButton
            }
        } label: {
            Label("More", systemImage: "ellipsis.circle")
        }
        .fixedSize()
        .accessibilityLabel("More \(session.workspaceMode.rawValue) Actions")
        .help("More \(session.workspaceMode.rawValue) actions")
        .disabled(session.interactionBlocked)
        .popover(isPresented: $settingsVisible, arrowEdge: .bottom) { annotationSettings }
    }

    private func toolButton(_ tool: DrawingTool, title: String) -> some View {
        Button { session.chooseAnnotationTool(tool) } label: {
            Label(title, systemImage: tool.icon)
        }
        .help(title).accessibilityLabel(title)
        .accessibilityValue(session.drawingTool == tool ? "Active" : "")
        .disabled(!canEdit)
    }

    private func markupButton(_ kind: DrawingAnnotation.DrawingKind) -> some View {
        let title = "\(kind.title) Selection"
        return Button { session.addTextMarkup(kind) } label: {
            Label(title, systemImage: kind == .highlight ? "highlighter" : kind == .underline ? "underline" : "strikethrough")
        }
        .help(title).accessibilityLabel(title)
        .disabled(!canEdit || !session.hasTextSelection)
    }

    private var annotationInsertCommands: some View {
        Group {
            Button("Add Text…") { session.beginPlacement(.addedText) }
            Button("Place Sticky Note") { session.chooseAnnotationTool(.note, panel: .markup) }
            Button("Add Image…") { session.beginPlacement(.image) }
            Button("Place Visual Signature…") { session.beginPlacement(.visualSignature) }
        }.disabled(!canEdit)
    }

    private var shapeCommands: some View {
        ForEach([DrawingTool.rectangle, .ellipse, .line, .arrow]) { tool in
            toolButton(tool, title: tool.title)
        }
    }

    private func showAnnotationSettings() {
        if session.placementToolsVisible { settingsPanel = .placement }
        else if session.drawingToolsVisible { settingsPanel = .drawing }
        else { settingsPanel = .markup }
        settingsVisible = true
    }

    private var annotationSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Annotation settings", selection: $settingsPanel) {
                Text("Markup").tag(AnnotationPanel.markup)
                Text("Placement").tag(AnnotationPanel.placement)
                Text("Drawing").tag(AnnotationPanel.drawing)
            }.pickerStyle(.segmented)
            switch settingsPanel {
            case .markup: BasicAnnotationTools(session: session)
            case .placement: PlacementTools(session: session)
            case .drawing: DrawingToolbar(session: session)
            }
        }.padding(12).frame(width: 500)
    }

    private var selectPagesButton: some View {
        Button {
            session.sidebarVisible = true
            session.selectionMenuRequested = true
        } label: { WorkspaceActionLabel(title:"Select",symbol:"checkmark.square") }
        .accessibilityLabel("Select Pages")
        .help("Open page selection in the sidebar").disabled(session.document == nil || session.interactionBlocked)
    }

    private var pageInsertCommands: some View {
        Group {
            Button("From PDF…") { session.assemblySheet = .insert }
            Button("Blank Page…") { session.assemblySheet = .blank }
        }.disabled(!canEdit)
    }

    private var rotationCommands: some View {
        Group {
            Button("Rotate Current Page Left") { session.rotateCurrentPage(.counterclockwise) }
            Button("Rotate Current Page Right") { session.rotateCurrentPage(.clockwise) }
        }.disabled(!session.canRotateCurrentPage)
    }

    private var extractButton: some View {
        Button { session.extractPresented = true } label: {
            WorkspaceActionLabel(title:"Extract…",symbol:"rectangle.portrait.and.arrow.right")
        }.help("Copy pages into a new PDF").accessibilityLabel("Extract Pages").disabled(!canEdit)
    }

    private var splitButton: some View {
        Button { session.splitPresented = true } label: { WorkspaceActionLabel(title:"Split…",symbol:"scissors") }
            .accessibilityLabel("Split Document")
            .help("Split this PDF into separate files").disabled(!canEdit)
    }

    private var deletePagesButton: some View {
        let enabled = session.canUseSelection && session.selectedPageIDs.count < session.pages.count
        return Button(role: .destructive) { session.requestDeletePages(session.selectedPageIDs) } label: {
            Label("Delete Selected Pages", systemImage: "trash")
                .foregroundStyle(enabled ? Color.red : Color.secondary)
        }
        .help("Delete selected pages after confirmation").disabled(!enabled)
    }

}
private struct PDFFindField: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: Int
    let submit: (String) -> Void
    let close: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.placeholderString = "Find in PDF"
        field.setAccessibilityLabel("Find in PDF")
        field.toolTip = "Press Return to search this PDF"
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.submitQuery(_:))
        field.cell?.sendsActionOnEndEditing = false
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        guard coordinator.focusRequest != focusRequest else { return }
        coordinator.focusRequest = focusRequest
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window, window.makeFirstResponder(field) else { return }
            field.selectText(nil)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PDFFindField
        var focusRequest: Int?
        init(_ parent: PDFFindField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        @objc func submitQuery(_ field: NSTextField) {
            parent.submit(field.currentEditor()?.string ?? field.stringValue)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            if command == #selector(NSResponder.cancelOperation(_:)) {
                parent.close()
                return true
            }
            return false
        }
    }
}

struct ZoomToolbarControls: View {
    @ObservedObject var session: DocumentSession
    var showsFitWidth = true
    var body: some View {
        HStack(spacing: 6) {
            Button(action: session.zoomOut) { Label("Zoom Out", systemImage: "minus.magnifyingglass") }
                .help("Zoom out (⌘−) · \(session.zoomDescription)").accessibilityLabel("Zoom Out").disabled(!session.canZoomOut)
            Menu {
                ZoomPresetCommands(session: session)
            } label: {
                Text(session.zoomLabel).monospacedDigit().frame(minWidth: 48)
            }
            .menuStyle(.borderlessButton).fixedSize()
            .help("\(session.zoomDescription). Choose a zoom percentage, Actual Size or Fit Width.")
            .accessibilityLabel("Zoom level").accessibilityValue(session.zoomDescription)
            .disabled(session.document == nil || session.interactionBlocked)
            Button(action: session.zoomIn) { Label("Zoom In", systemImage: "plus.magnifyingglass") }
                .help("Zoom in (⌘+) · \(session.zoomDescription)").accessibilityLabel("Zoom In").disabled(!session.canZoomIn)
            if showsFitWidth {
                Button(action: session.fitWidth) { WorkspaceActionLabel(title:"Fit Width",symbol:"arrow.left.and.right") }
                    .help("Reset zoom to Fit Width (⌘0); adjusts when the window or panels resize")
                    .accessibilityLabel("Fit Width (Reset Zoom)").disabled(session.document == nil || session.interactionBlocked)
            }
        }.fixedSize()
    }
}
private struct ZoomPresetCommands: View {
    @ObservedObject var session: DocumentSession
    var body: some View {
        Button("Fit Width (Auto)", action: session.fitWidth).disabled(session.document == nil || session.interactionBlocked)
        Button("Fit Page") { if let p=session.presentationController {p.fitPage()} else {session.fitPage()} }.disabled(session.presentationController == nil && (session.document == nil || session.interactionBlocked))
        Button("Actual Size (100%)") { session.setZoom(percent: 100) }.disabled(!session.canSetZoom(percent: 100))
        Divider()
        ForEach([25,50,75,125,150,200,400,800], id: \.self) { percent in
            Button("\(percent)%") { session.setZoom(percent: percent) }.disabled(!session.canSetZoom(percent: percent))
        }
    }
}
private struct TabMemoryDetails: View {
    let documentID:UUID
    @State private var previews=0
    @State private var resident:UInt64=0
    @State private var expanded=false
    var body: some View {
        DisclosureGroup("Memory usage",isExpanded:$expanded) {
            VStack(alignment:.leading,spacing:6) {
                Text("Tab previews: "+ByteCountFormatter.string(fromByteCount:Int64(previews),countStyle:.memory))
                Text("App resident: "+ByteCountFormatter.string(fromByteCount:Int64(resident),countStyle:.memory))
                Text("Preview buffers only for this tab. App memory includes all tabs and shared PDFKit data, excluding separate workers.")
                    .foregroundStyle(.secondary)
            }.font(.caption).padding(.top,4)
        }
        .task(id:expanded ? documentID : nil) {
            guard expanded else{return}
            while !Task.isCancelled {
                let bytes=await ThumbnailRenderer.shared.previewBytes(for:documentID)
                guard !Task.isCancelled else{return}
                previews=bytes
                resident=DocumentResourcePolicy.residentBytes()
                do {try await Task.sleep(nanoseconds:2_000_000_000)} catch {return}
            }
        }
    }
}

struct InspectorPanel: View {
    @ObservedObject var session: DocumentSession
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Document information").font(.headline)
                Spacer()
                Button { session.inspectorVisible = false } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).help("Hide Document Information").accessibilityLabel("Hide Document Information")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let security=session.sourceSecurity{Text("Source protection: "+security.summary).font(.caption).textSelection(.enabled)}
                    Text(session.name).font(.headline).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Label(session.isDirty ? "Unsaved changes" : "Saved", systemImage: session.isDirty ? "pencil.circle" : "checkmark.circle")
                        .foregroundStyle(session.isDirty ? Color.orange : Color.secondary)
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
                        GridRow { Text("Pages").foregroundStyle(.secondary); Text("\(session.pages.count)") }
                        GridRow { Text("Viewing").foregroundStyle(.secondary); Text("Page \(session.currentPage)") }
                        if let rotation = session.currentPageRotation { GridRow { Text("Rotation").foregroundStyle(.secondary); Text("\(rotation)°") } }
                        GridRow { Text("Revision").foregroundStyle(.secondary); Text("\(session.revision)") }
                    }.font(.callout)
                    Text("Author: \(session.document?.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String ?? "—")")
                        .font(.caption).textSelection(.enabled)
                    Divider()
                    if let id=session.documentID,!session.previewsSuspended {TabMemoryDetails(documentID:id)}
                    Label("Entirely local processing", systemImage: "network.slash").font(.subheadline)
                    Text("No uploads, cloud API or telemetry.").font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("Processing diagnostics") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(session.engineStatus).font(.caption)
                            Button("Check Python Engine") { session.run("health") }.disabled(session.interactionBlocked).help("Check whether the bundled local processing engine is available")
                            Button("Inspect source with Python") { session.run("inspect_document") }.disabled(session.document == nil || session.interactionBlocked).help("Inspect the original PDF locally without changing it")
                            Text("Inspects the immutable source without changing the PDF.").font(.caption).foregroundStyle(.secondary)
                            if session.report != nil { Button("Export inspection report…") { session.save(reportOnly: true) }.help("Save the completed local inspection report as JSON") }
                        }.padding(.top, 8)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Text("Development preview · English/Hindi localization pending").font(.caption2).foregroundStyle(.secondary)
        }.padding(16).frame(minWidth: 240, idealWidth: 270, maxWidth: 330)
    }
}
@main struct SecurePDFApp: App {
    @NSApplicationDelegateAdaptor(ApplicationLifecycle.self) private var lifecycle
    var body: some Scene {
        WindowGroup("SecurePDF", id: "workspace", for: UUID.self) { $requestID in
            DocumentWindowContent(lifecycle: lifecycle, requestID: requestID)
        }
        .commands { FocusedWorkspaceCommands(lifecycle: lifecycle) }
    }
}

private struct DocumentWindowContent: View {
    let lifecycle: ApplicationLifecycle
    let requestID: UUID?
    @Environment(\.openWindow) private var openWindow
    @StateObject private var session: DocumentSession

    init(lifecycle: ApplicationLifecycle, requestID: UUID?) {
        self.lifecycle = lifecycle
        self.requestID = requestID
        _session = StateObject(wrappedValue: DocumentSession(recentFiles: lifecycle.recents, draftStore: lifecycle.draftStore, recoveryEnabled: true))
    }

    var body: some View {
        DocumentWorkspace(session: session)
            .focusedSceneValue(\.workspaceSession, session)
            .background(DocumentWindowBridge(session: session, lifecycle: lifecycle, requestID: requestID).frame(width: 0, height: 0))
            .onAppear {
                let router = lifecycle
                let current=session
                current.openInNewWindow = { [weak current,weak router] url in
                    guard let router else{return}
                    if let id=router.queueOpen(url,relativeTo:current?.documentWindow) {router.presentQueued(id)}
                }
                current.openOutputInNewTab = { [weak current,weak router] review in
                    guard let router else{return}
                    if let id=router.queueOpen(review.url,relativeTo:current?.documentWindow,review:review) {router.presentQueued(id)}
                }
                router.createTab = { [weak router] parent in
                    guard let router else{return}
                    if let id=router.queueEmpty(relativeTo:parent,asTab:true) {router.presentQueued(id)}
                }
            }
    }
}

struct WorkspaceSessionKey: FocusedValueKey {
    typealias Value = DocumentSession
}

extension FocusedValues {
    var workspaceSession: DocumentSession? {
        get { self[WorkspaceSessionKey.self] }
        set { self[WorkspaceSessionKey.self] = newValue }
    }
}

private struct FocusedWorkspaceCommands: Commands {
    @ObservedObject var lifecycle: ApplicationLifecycle
    @FocusedValue(\.workspaceSession) private var focusedSession

    var body: some Commands {
        WorkspaceCommands(session: focusedSession ?? lifecycle.activeSession ?? lifecycle.emptySession, lifecycle: lifecycle)
    }
}

private struct WorkspaceCommands: Commands {
    @ObservedObject var session: DocumentSession
    let lifecycle: ApplicationLifecycle
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var helpWindow = HelpWindowController.shared

    private func openRecent(_ url: URL) {
        if session.documentWindow != nil { session.open(url) }
        else { if let id=lifecycle.queueOpen(url) {lifecycle.presentQueued(id)} }
    }

    var body: some Commands {
            CommandGroup(replacing: .help) {
                Button("SecurePDF Help") { helpWindow.show() }.keyboardShortcut("?", modifiers: .command)
            }
            CommandGroup(replacing: .newItem) {
                Button("New Tab") {if let id=lifecycle.queueEmpty(relativeTo:session.documentWindow,asTab:true) {lifecycle.presentQueued(id)}}.keyboardShortcut("t")
                Button("New Window") { if let id=lifecycle.queueEmpty(relativeTo:nil,asTab:false) {lifecycle.presentQueued(id)} }.keyboardShortcut("n")
                Button("Open…") {
                    if session.documentWindow != nil { session.openPanel() }
                    else { lifecycle.choosePDFWithoutWindow(open: openRecent) }
                }.keyboardShortcut("o").disabled(session.interactionBlocked)
                OpenRecentCommands(session: session, recents: session.recents, open: openRecent)
                Toggle("Reopen Clean PDF Tabs at Launch",isOn:Binding(get:{lifecycle.reopenTabs},set:{lifecycle.reopenTabs=$0}))
                    .help("Remember local bookmarks and reading positions on normal quit. Excludes protected files, edited copies and output reviews.")
                Button((session.documentWindow?.tabGroup?.windows.count ?? 0)>1 ? "Close Tab":"Close Window") {
                    if let presentation=session.presentationController { presentation.exit() } else if helpWindow.isKey { helpWindow.close() } else { session.documentWindow?.performClose(nil) }
                }.keyboardShortcut("w")
                    .disabled(session.presentationController == nil && !helpWindow.isKey && (session.documentWindow == nil || session.interactionBlocked))
                Button("Recover Unsaved Drafts…", action: session.showRecovery)
                    .disabled(session.documentWindow == nil || session.interactionBlocked)
                Divider()
                Menu("Create PDF From") { PDFCreationCommands(session: session) }.disabled(session.interactionBlocked)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo", action: session.undo).keyboardShortcut("z").disabled(!session.canUndo)
                Button("Redo", action: session.redo).keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!session.canRedo)
            }
            CommandGroup(after: .pasteboard) {
                Button("Find…") {
                    if helpWindow.isKey { helpWindow.find() } else { session.showFind() }
                }.keyboardShortcut("f").disabled(!helpWindow.isKey && (session.document == nil || session.interactionBlocked))
                Button("Find Next", action: session.nextMatch).keyboardShortcut("g").disabled(session.matches.isEmpty || session.interactionBlocked)
                Button("Find Previous", action: session.previousMatch).keyboardShortcut("g", modifiers: [.command, .shift])
                    .disabled(session.matches.isEmpty || session.interactionBlocked)
            }
            CommandGroup(after: .toolbar) {
                Button("Next Tab") {session.documentWindow?.selectNextTab(nil)}
                    .keyboardShortcut(.tab,modifiers:.control)
                    .disabled((session.documentWindow?.tabGroup?.windows.count ?? 0)<2 || session.documentWindow?.attachedSheet != nil)
                Button("Previous Tab") {session.documentWindow?.selectPreviousTab(nil)}
                    .keyboardShortcut(.tab,modifiers:[.control,.shift])
                    .disabled((session.documentWindow?.tabGroup?.windows.count ?? 0)<2 || session.documentWindow?.attachedSheet != nil)
                Button("Show All Tabs") {session.documentWindow?.toggleTabOverview(nil)}
                    .disabled((session.documentWindow?.tabGroup?.windows.count ?? 0)<2)
                Button("Move Tab to New Window") {session.documentWindow?.moveTabToNewWindow(nil)}
                    .disabled((session.documentWindow?.tabGroup?.windows.count ?? 0)<2 || session.documentWindow?.attachedSheet != nil)
                Divider()
                Button(session.presentationController == nil ? "Presentation Mode" : "Exit Presentation") {
                    if let presentation=session.presentationController { presentation.exit() }
                    else { session.startPresentation() }
                }.keyboardShortcut("p", modifiers:[.command,.option])
                    .disabled(session.presentationController?.isTransitioning == true || (session.presentationController == nil && !session.canPresentDocument))
                Divider()
                ForEach(WorkspaceMode.allCases) { mode in
                    Button("\(mode.rawValue) Mode") { session.setWorkspaceMode(mode) }
                }
                Button("Previous Page") { if let p=session.presentationController {p.navigate(forward:false)} else {session.navigatePage(forward:false)} }.disabled(!(session.presentationController?.canPrevious ?? session.canNavigatePage(forward:false)))
                Button("Next Page") { if let p=session.presentationController {p.navigate(forward:true)} else {session.navigatePage(forward:true)} }.disabled(!(session.presentationController?.canNext ?? session.canNavigatePage(forward:true)))
                Toggle("Pages Sidebar", isOn: $session.sidebarVisible).keyboardShortcut("s", modifiers: [.command, .option])
                Toggle("Document Information", isOn: $session.inspectorVisible).keyboardShortcut("i", modifiers: [.command, .option])
                Divider()
                Button("Zoom In") { if let p=session.presentationController {p.zoom(increase:true)} else {session.zoomIn()} }.keyboardShortcut("+").disabled(!(session.presentationController?.canZoomIn ?? session.canZoomIn))
                Button("Zoom Out") { if let p=session.presentationController {p.zoom(increase:false)} else {session.zoomOut()} }.keyboardShortcut("-").disabled(!(session.presentationController?.canZoomOut ?? session.canZoomOut))
                Button("Fit Width (Reset Zoom)", action: session.fitWidth).keyboardShortcut("0").disabled(session.document == nil || session.interactionBlocked)
                Button("Fit Page") { if let p=session.presentationController {p.fitPage()} else {session.fitPage()} }.disabled(session.presentationController == nil && (session.document == nil || session.interactionBlocked))
                Button("Actual Size (100%)") { if let p=session.presentationController {p.actualSize()} else {session.setZoom(percent:100)} }.keyboardShortcut("1").disabled(session.presentationController == nil && !session.canSetZoom(percent:100))
            }
            CommandMenu("Annotate"){
                Button("Edit Existing Text…", action: session.beginExistingText)
                    .disabled(!session.textEditingCapability.canStart)
                Button("Text Editing Support…") { session.textSupportPresented=true }.disabled(session.interactionBlocked)
                Button("Add Text…"){session.beginPlacement(.addedText)}.disabled(session.document==nil || session.editingBlocked)
                Button("Add Image…"){session.beginPlacement(.image)}.disabled(session.document==nil || session.editingBlocked)
                Button("Place Visual Signature…"){session.beginPlacement(.visualSignature)}.disabled(session.document==nil || session.editingBlocked)
                Button("Edit Selected Placement…"){session.editSelectedPlacement()}.disabled(session.selectedDrawingModel?.kind.isPlacement != true || session.editingBlocked)
                Divider()

                Button("Select Text"){session.chooseAnnotationTool(.read, panel: .markup)}.disabled(session.document==nil || session.editingBlocked)
                Button("Select Annotations"){session.chooseAnnotationTool(.select, panel: .markup)}.disabled(session.document==nil || session.editingBlocked)
                Divider()
                Button("Highlight Selection"){session.chooseAnnotationTool(.read, panel: .markup);session.addTextMarkup(.highlight)}.disabled(!session.hasTextSelection || session.editingBlocked)
                Button("Underline Selection"){session.chooseAnnotationTool(.read, panel: .markup);session.addTextMarkup(.underline)}.disabled(!session.hasTextSelection || session.editingBlocked)
                Button("Strikeout Selection"){session.chooseAnnotationTool(.read, panel: .markup);session.addTextMarkup(.strikeout)}.disabled(!session.hasTextSelection || session.editingBlocked)
                Button("Place Sticky Note"){session.chooseAnnotationTool(.note, panel: .markup)}.disabled(session.document==nil || session.editingBlocked)
                Divider()
                Menu("Shapes & Drawing") {
                    ForEach([DrawingTool.ink, .rectangle, .ellipse, .line, .arrow]) { tool in
                        Button(tool.title) { session.chooseAnnotationTool(tool) }
                    }
                    Button("Drawing Options") { session.chooseAnnotationTool(.read, panel: .drawing) }
                }.disabled(session.document == nil || session.editingBlocked)
                Button("Edit Note…"){session.editSelectedNote()}.disabled(session.selectedDrawingModel?.kind != .note || session.editingBlocked)
                Button("Delete Selected Annotation"){session.deleteDrawing()}.disabled(session.selectedDrawingModel==nil || session.editingBlocked)
            }
            CommandMenu("Pages") {
                Menu("Select Pages") {
                    Button("All Pages", action: session.selectAllPages)
                    Button("Odd Pages") { session.selectPageParity(odd: true) }
                    Button("Even Pages") { session.selectPageParity(odd: false) }.disabled(session.pages.count < 2)
                    Button("Choose Page Range…") { session.sidebarVisible = true; session.selectionMenuRequested = true; session.selectionRangeRequested = true }
                    Button("Invert Selection", action: session.invertPageSelection)
                    Button("Clear Selection", action: session.clearSelection).disabled(session.selectedPageIDs.isEmpty)
                }.disabled(session.document == nil || session.interactionBlocked)
                Divider()
                Button("Crop Pages…"){session.beginCrop()}.disabled(session.document==nil || session.editingBlocked)
                Button("Watermark…"){session.beginDecoration(.watermark)}.disabled(session.document==nil || session.editingBlocked).help("Add, replace or remove a text/image watermark on chosen pages")
                Button("Header, Footer & Page Numbers…"){session.beginDecoration(.headerFooter)}.disabled(session.document==nil || session.editingBlocked).help("Add, update or remove headers, footers and page numbers")
                Divider()
                Button("Extract Pages…"){session.extractPresented=true}.disabled(session.document == nil || session.editingBlocked)
                Button("Split Document…"){session.splitPresented=true}.disabled(session.document == nil || session.editingBlocked)
                Divider()
                Button("Insert Pages from PDF…"){session.assemblySheet = .insert}.disabled(session.document == nil || session.editingBlocked)
                Button("Insert Blank Page…"){session.assemblySheet = .blank}.disabled(session.document == nil || session.editingBlocked)
                Button("Merge PDFs…"){session.assemblySheet = .merge}.disabled(session.editingBlocked)
                Divider()
                PageSelectionMenu(session: session)
                Button("Reverse Page Order", action: session.reversePageOrder)
                    .disabled(session.pages.count < 2 || session.editingBlocked)
                Divider()
                Button("Rotate Left 90°") { session.rotateCurrentPage(.counterclockwise) }
                    .keyboardShortcut("r", modifiers: [.command, .shift]).disabled(!session.canRotateCurrentPage)
                Button("Rotate Right 90°") { session.rotateCurrentPage(.clockwise) }
                    .keyboardShortcut("r").disabled(!session.canRotateCurrentPage)
            }
            CommandMenu("Tools") {
                Button("Permanent Redaction…") { session.redactionPresented = true }
                    .disabled(!session.canExportFormats || !PermanentRedaction.available(resources: session.engineResources))
                Button("Recognize Text (OCR)…") { session.ocrPresented = true }.disabled(!session.canExportFormats)
                Button("Compress PDF…") { session.compressionPresented = true }
                    .disabled(!session.canExportFormats || !PDFSecurity.available(resources: session.engineResources))
                Divider()
                Button("Protect Document…", action: session.protectDocument).disabled(session.document == nil || session.editingBlocked)
                Button("Unlock Editing with Owner Password…", action: session.unlockEditing)
                    .disabled(session.sourceSecurity?.restricted != true || session.interactionBlocked)
                Divider()
                Button("Document Information…") { session.inspectorVisible = true }.disabled(session.document == nil)
            }
            if Bundle.main.object(forInfoDictionaryKey: "SecurePDFValidationTools") as? Bool == true {
                CommandMenu("Validation") {
                    Button("Rotate Current Page 90°", action: session.rotateValidationPage)
                        .disabled(session.document == nil || session.interactionBlocked)
                }
            }
            DocumentOutputCommands(session: session)
    }
}

private struct DocumentOutputCommands: Commands {
    @ObservedObject var session: DocumentSession

    var body: some Commands {
        CommandGroup(replacing: .saveItem) {
            Button("Save") { session.save() }.keyboardShortcut("s").disabled(!session.canSaveCopy)
            Button("Save As…") { session.save() }.keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!session.canSaveCopy)
            Divider()
            Menu("Export") { WorkspaceExportCommands(session: session) }.disabled(!session.canExportFormats)
        }
        CommandGroup(replacing: .printItem) {
            Button("Page Setup…", action: session.beginPageSetup).disabled(!session.canPrintFromMenu)
            Button("Print…", action: session.beginPrint).keyboardShortcut("p").disabled(!session.canPrintFromMenu)
        }
    }
}

private struct OpenRecentCommands: View {
    @ObservedObject var session: DocumentSession
    @ObservedObject var recents: RecentFiles
    let open: (URL) -> Void
    var body: some View {
        Menu("Open Recent") {
            ForEach(recents.entries, id: \.self) { url in Button(url.lastPathComponent) { open(url) } }
        }.disabled(session.interactionBlocked || recents.entries.isEmpty)
    }
}

private struct PDFCreationCommands: View {
    @ObservedObject var session: DocumentSession
    var shortcutEnabled = true
    var body: some View {
        Button("Images…") { session.imageCreatePresented = true }
        Button("Office Document…") { session.officeCreatePresented = true }
        Button("Text or HTML…") { session.textCreatePresented = true }.keyboardShortcut(shortcutEnabled ? KeyboardShortcut("n", modifiers: [.command, .shift]) : nil)
    }
}

struct WorkspaceExportCommands: View {
    @ObservedObject var session: DocumentSession
    var body: some View {
        Group {
            Button("Word Document (.docx)…") { session.docxExportPresented = true }
            Button("Excel Workbook (.xlsx)…") { session.xlsxExportPresented = true }
                .disabled(!PDFToXLSX.available(resources: session.engineResources))
            Button("PowerPoint Presentation (.pptx)…") { session.pptxExportPresented = true }
            Button("Rich Text Format (.rtf)…") { session.rtfExportPresented = true }
            Divider()
            Button("Images…") { session.showPageExport(.png) }
            Button("Plain Text…") { session.showPageExport(.text) }
        }.disabled(!session.canExportFormats)
    }
}
