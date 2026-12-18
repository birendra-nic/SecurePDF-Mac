import AppKit
import SwiftUI

/// NSHostingController does not populate a scene toolbar. Keep six native
/// overflow-capable items using the existing session command handlers.
@MainActor final class NativeDocumentToolbar:NSObject,NSToolbarDelegate {
    let session:DocumentSession
    let toolbar=NSToolbar(identifier:"SecurePDF.DocumentActions")
    static let actions=["sidebar","open","save","find","export","inspector"]
    init(session:DocumentSession) {
        self.session=session;super.init();toolbar.delegate=self
        toolbar.displayMode = .iconOnly
    }
    func toolbarDefaultItemIdentifiers(_ toolbar:NSToolbar)->[NSToolbarItem.Identifier] {
        Self.actions.map{NSToolbarItem.Identifier($0)}
    }
    func toolbarAllowedItemIdentifiers(_ toolbar:NSToolbar)->[NSToolbarItem.Identifier] {toolbarDefaultItemIdentifiers(toolbar)}
    func toolbar(_ toolbar:NSToolbar,itemForItemIdentifier id:NSToolbarItem.Identifier,willBeInsertedIntoToolbar:Bool)->NSToolbarItem? {
        guard Self.actions.contains(id.rawValue) else{return nil}
        let item=NSToolbarItem(itemIdentifier:id)
        let width:CGFloat = ["open":82,"save":122,"export":100][id.rawValue] ?? 38
        let control=NSHostingView(rootView:NativeDocumentToolbarControl(session:session,action:id.rawValue).frame(width:width,height:32))
        item.view=control;item.label=id.rawValue.capitalized
        item.minSize=NSSize(width:width,height:32);item.maxSize=item.minSize
        return item
    }
}
private struct NativeDocumentToolbarControl:View {
    @ObservedObject var session:DocumentSession
    let action:String
    private var inspectorFits:Bool {(session.documentWindow?.contentView?.bounds.width ?? 1100) >= (session.sidebarVisible ? 934:662)}
    @ViewBuilder var body:some View {
        Group {
            switch action {
            case "sidebar":
                Button {session.sidebarVisible.toggle()} label:{Image(systemName:"sidebar.left")}
                    .help("Show or hide Pages Sidebar (⌥⌘S)").accessibilityLabel("Pages Sidebar")
            case "open":
                Button(action:session.openPanel){WorkspaceActionLabel(title:"Open",symbol:"folder")}
                    .disabled(session.interactionBlocked).help("Open a PDF from this Mac (⌘O)").accessibilityLabel("Open PDF")
            case "save":
                Button {session.save()} label:{WorkspaceActionLabel(title:"Save Copy…",symbol:"square.and.arrow.down")}
                    .disabled(!session.canSaveCopy).help("Save a separate PDF copy (⌘S); the original stays protected").accessibilityLabel("Save PDF Copy")
            case "find":
                Button(action:session.showFind){Image(systemName:"magnifyingglass")}
                    .disabled(session.document == nil || session.interactionBlocked).help("Find in PDF (⌘F)").accessibilityLabel("Find")
            case "export":
                Menu {
                    Button("Save As…"){session.save()}
                    Divider();WorkspaceExportCommands(session:session)
                } label:{WorkspaceActionLabel(title:"Export",symbol:"square.and.arrow.up")}
                .disabled(session.document == nil || session.interactionBlocked).help("Save a PDF copy or export to another format").accessibilityLabel("Export")
            default:
                Button {session.inspectorVisible.toggle()} label:{Image(systemName:"info.circle")}
                    .help("Show or hide Document Information (⌥⌘I)").accessibilityLabel("Document Information")
                    .popover(isPresented:Binding(get:{session.inspectorVisible && !inspectorFits},set:{if !$0 && !inspectorFits {session.inspectorVisible=false}})) {
                        InspectorPanel(session:session).frame(width:300,height:440)
                    }
            }
        }.buttonStyle(.bordered).controlSize(.regular)
    }
}
