import SwiftUI
import PDFKit
import UniformTypeIdentifiers

@MainActor final class AssemblyDraft: ObservableObject {
    @Published var inputs:[AssemblyInput]=[]
    @Published var preparing=false
    @Published var choosing=false
    @Published var fraction=0.0
    @Published var error:String?
    @Published var destination:URL?
    @Published var completed=false
    private var token:WorkCancellation?
    private var cleanupRoots:Set<URL>=[]
    deinit {
        token?.cancel()
        let roots=cleanupRoots
        Task.detached {for root in roots {try? FileManager.default.removeItem(at:root)}}
    }
    func cancel() {token?.cancel()}
    func addFiles(multiple:Bool, window:NSWindow?, resources:URL?) async {
        guard !preparing,!choosing else{return}
        choosing=true;error=nil
        let panel=NativePanels.pdfAssemblyOpen();panel.title=multiple ? "Add PDFs to Merge" : "Choose PDF to Insert";panel.prompt=multiple ? "Add PDFs":"Add PDF";panel.allowsMultipleSelection=multiple
        let urls:[URL]=await withCheckedContinuation{c in panel.begin{c.resume(returning:$0 == .OK ? panel.urls : [])}}
        choosing=false;guard !urls.isEmpty else{return}
        preparing=true;fraction=0
        let token=WorkCancellation();self.token=token
        defer{preparing=false;self.token=nil}
        var added: [AssemblyInput] = []
        var accepted = false
        defer {
            if !accepted {
                let roots = added.map(\.workspace)
                Task.detached { for root in roots { try? FileManager.default.removeItem(at: root) } }
            }
        }
        do {
            for (index, url) in urls.enumerated() {
                let input = try await prepare(url, window: window, resources: resources, token: token) { part in
                    let value = (Double(index) + part) / Double(urls.count)
                    Task { @MainActor in if self.token === token { self.fraction = value } }
                }
                added.append(input)
                try token.check()
                try AssemblyPolicy.budget(inputs + added)
                fraction = Double(index + 1) / Double(urls.count)
            }
            cleanupRoots.formUnion(added.map(\.workspace))
            inputs.append(contentsOf: added)
            accepted = true
        } catch is CancellationError {self.error="Preparation cancelled. No working pages or output files were changed."}
        catch {self.error=error.localizedDescription}
    }
    private func prepare(_ url: URL, window: NSWindow?, resources: URL?, token: WorkCancellation,
                         progress: @escaping @Sendable (Double) -> Void) async throws -> AssemblyInput {
        var password: String?
        while true {
            try token.check()
            let attempt = password
            password = nil
            do {
                return try await Task.detached {
                    try AssemblyLoader.prepare(url, cancellation: token, password: attempt, resources: resources, progress: progress)
                }.value
            } catch {
                let message: String?
                switch error {
                case PDFSecurityError.passwordRequired: message = nil
                case PDFSecurityError.wrongPassword: message = "The password did not unlock this PDF."
                case PDFSecurityError.ownerRequired: message = "This operation requires the owner password."
                case is CancellationError: throw CancellationError()
                default: throw DocumentError.preservation("\(url.lastPathComponent) — \(error.localizedDescription)")
                }
                guard let window = window?.attachedSheet ?? window ?? NSApp.keyWindow else { throw error }
                guard let value = await PasswordDialogs.askPassword(window: window, owner: true, error: message,
                                                                    assemblyName: url.lastPathComponent) else {
                    throw CancellationError()
                }
                password = value
            }
        }
    }
    func remove(_ id:UUID) {
        guard !preparing,!choosing,let item=inputs.first(where:{$0.id==id}) else{return}
        inputs.removeAll{$0.id==id};Task.detached{try? FileManager.default.removeItem(at:item.workspace)}
    }
    func move(_ index:Int,up:Bool) {
        let target=index+(up ? -1:1)
        guard inputs.indices.contains(index),inputs.indices.contains(target) else{return}
        inputs.swapAt(index,target)
    }
    func chooseDestination() async {
        guard !preparing,!choosing else{return}
        choosing=true;defer{choosing=false}
        let panel=NSSavePanel();panel.title="Save Merged PDF";panel.allowedContentTypes=[.pdf];panel.nameFieldStringValue="merged.pdf"
        let selected:URL?=await withCheckedContinuation{c in panel.begin{c.resume(returning:$0 == .OK ? panel.url : nil)}}
        if let selected {destination=selected}
    }
    func blank(_ size:CGSize) async throws -> [AssemblyInput] {
        preparing=true;let token=WorkCancellation();self.token=token
        defer{preparing=false;self.token=nil}
        let input=try await Task.detached{try AssemblyLoader.blank(size:size,cancellation:token)}.value
        cleanupRoots.insert(input.workspace);inputs.append(input);try token.check();return [input]
    }
}

struct AssemblyWorkspaceSheet: View {
    @ObservedObject var session:DocumentSession
    let mode:AssemblySheet
    @StateObject private var draft=AssemblyDraft()
    @State private var placement:Int
    @State private var position:String
    @State private var blankKind=0
    @State private var committing=false
    @State private var expectedID:UUID?
    @State private var expectedRevision:UInt64
    init(session:DocumentSession,mode:AssemblySheet) {
        self.session=session;self.mode=mode
        let after: Bool
        switch mode {
        case .move(_, let value), .insertAt(_, let value): after = value
        default: after = true
        }
        _placement=State(initialValue:after ? 1:0)
        var target=session.currentPage
        if case .move(let ids,_)=mode,let index=session.pages.firstIndex(where:{!ids.contains($0.id)}) {target=index+1}
        if case .insertAt(let pageID, _) = mode,
           let index = session.pages.firstIndex(where: { $0.id == pageID }) { target = index + 1 }
        _position=State(initialValue:String(target))
        _expectedID=State(initialValue:session.documentID);_expectedRevision=State(initialValue:session.revision)
    }
    private var merging:Bool {if case .merge=mode{return true};return false}
    private var moving:Bool {if case .move=mode{return true};return false}
    private var blank:Bool {if case .blank=mode{return true};return false}
    private var title:String {merging ? "Merge PDFs" : moving ? "Move Pages" : blank ? "Insert Blank Page" : "Insert Pages from PDF"}
    private var waiting:Bool {draft.preparing || draft.choosing || session.busy || committing}
    private var rangeIssue:String? {
        for input in draft.inputs {do{_ = try input.positions}catch{return "\(input.name): \(error.localizedDescription)"}}
        let limit=merging ? 1000:1000-session.pages.count
        if total>limit {return merging ? "The merged PDF would contain \(total) pages. Choose ranges totaling at most 1,000 pages." : "Only \(limit) more pages can be inserted. Choose a smaller range; the working PDF limit is 1,000 pages."}
        if blank && session.pages.count>=1000 {return "This PDF already has 1,000 pages. Remove pages or work in a separate document before inserting a blank page."}
        return nil
    }
    private var total:Int {draft.inputs.reduce(0){$0+((try? $1.positions.count) ?? 0)}}
    private var targetPosition:Int? {Int(position.trimmingCharacters(in:.whitespacesAndNewlines))}
    private var positionIssue:String? {
        guard !merging else{return nil}
        guard session.documentID==expectedID,session.revision==expectedRevision else{return "The document changed. Cancel and reopen this sheet."}
        if placement==2 {return nil}
        guard let value=targetPosition,(1...max(1,session.pages.count)).contains(value) else{return "Enter a destination page from 1 to \(session.pages.count)."}
        if case .move(let ids,_)=mode,ids.contains(session.pages[value-1].id) {return "Choose a destination outside the pages being moved."}
        return nil
    }
    private var canCommit:Bool {
        if waiting || positionIssue != nil || rangeIssue != nil {return false}
        if moving {return true}
        if blank {return session.pages.count<1000}
        return total>0 && total <= (merging ? 1000:1000-session.pages.count) && (merging ? draft.inputs.count>=2 && draft.destination != nil : draft.inputs.count==1)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {Text(title).font(.title2.bold());Spacer();Label("Offline",systemImage:"lock.shield").font(.caption).foregroundStyle(.secondary)}
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
            if draft.completed {
                Label("Merged PDF saved and reopened for validation",systemImage:"checkmark.circle.fill").foregroundStyle(.green)
                Text("\(draft.inputs.count) PDFs · \(total) pages. Originals and the current workspace are unchanged.")
                if let url=draft.destination {
                    Text(url.lastPathComponent).textSelection(.enabled)
                    Button("Show in Finder"){NSWorkspace.shared.activateFileViewerSelecting([url])}.help("Reveal the validated output file")
                }
            } else {
                if moving {
                    if case .move(let ids,_)=mode {Text("Move \(ids.count) page(s) together, keeping their relative order. One Undo restores the previous order.").font(.callout)}
                } else if blank {
                    Picker("Page size",selection:$blankKind) {
                        Text("Match current page's visible size").tag(0);Text("A4 portrait").tag(1);Text("US Letter portrait").tag(2)
                    }.disabled(waiting)
                } else {
                    HStack {
                        Button(merging ? "Add PDFs…" : "Choose PDF…"){Task{await draft.addFiles(multiple:merging, window:session.documentWindow, resources:session.engineResources)}}
                            .help(merging ? "Choose multiple local PDFs; order and ranges can be changed below" : "Choose the source PDF, then select the pages to import")
                            .disabled(waiting || (!merging && !draft.inputs.isEmpty))
                        Text("\(draft.inputs.count) files · \(total) selected pages").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    ScrollView {
                        LazyVStack(spacing:12) {
                            ForEach(Array(draft.inputs.enumerated()),id:\.element.id) {index,input in
                                HStack(alignment:.top,spacing:12) {
                                    AssemblyPreview(input:input).frame(width:60,height:84)
                                    VStack(alignment:.leading,spacing:6) {
                                        Text("\(index+1). \(input.name)").font(.headline).lineLimit(2)
                                        HStack {
                                            Text("Pages:")
                                            TextField("1-3,5",text:Binding(get:{draft.inputs.first(where:{$0.id==input.id})?.range ?? ""},set:{value in if let i=draft.inputs.firstIndex(where:{$0.id==input.id}){draft.inputs[i].range=value}}))
                                                .textFieldStyle(.roundedBorder).accessibilityLabel("Page range for \(input.name)")
                                                .help("Valid positions: 1–\(input.pages.count). Ranges are normalized into document order.")
                                        }
                                        Text("\((try? input.positions.count) ?? 0) of \(input.pages.count) pages · Preview: first selected page").font(.caption).foregroundStyle(.secondary)
                                    }
                                    VStack(spacing:6) {
                                        if merging {
                                            Button{draft.move(index,up:true)}label:{Image(systemName:"arrow.up")}.disabled(index==0).help("Move file earlier").accessibilityLabel("Move \(input.name) earlier")
                                            Button{draft.move(index,up:false)}label:{Image(systemName:"arrow.down")}.disabled(index==draft.inputs.count-1).help("Move file later").accessibilityLabel("Move \(input.name) later")
                                        }
                                        Button{draft.remove(input.id)}label:{Image(systemName:"xmark")}.help("Remove this input from the list; the file is not deleted").accessibilityLabel("Remove \(input.name) from inputs")
                                    }.buttonStyle(.bordered).controlSize(.small)
                                }.padding(10).background(Color(nsColor:.controlBackgroundColor)).clipShape(RoundedRectangle(cornerRadius:8)).disabled(waiting)
                            }
                        }
                    }.frame(height:merging ? 220:150)
                }
                if !merging {
                    HStack {
                        Picker("Place",selection:$placement) {Text("Before page").tag(0);Text("After page").tag(1);Text("At end").tag(2)}.frame(width:240)
                        if placement != 2 {TextField("Page",text:$position).frame(width:70).textFieldStyle(.roundedBorder).accessibilityLabel("Destination page position");Text("of \(session.pages.count)").foregroundStyle(.secondary)}
                    }.disabled(waiting)
                } else {
                    HStack {
                        Button("Choose Destination…"){Task{await draft.chooseDestination()}}.help("Choose a new PDF name; native overwrite confirmation applies").disabled(waiting)
                        Text(draft.destination?.lastPathComponent ?? "No destination chosen").font(.caption).lineLimit(1)
                    }
                }
                if draft.inputs.contains(where: { $0.source.requiresProtection }) {
                    Label(merging ? "Merged output requires new passwords." : "Save As requires password protection while imported pages remain.",
                          systemImage: "lock").font(.callout)
                }
                if let issue=positionIssue ?? rangeIssue {Text(issue).font(.caption).foregroundStyle(.red).fixedSize(horizontal:false,vertical:true)}
                if !moving {
                    Text("Local bookmarks follow included pages. Forms, signatures, internal links and tagged PDFs are blocked for assembly.").font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("Preservation policy") {
                        ScrollView {Text(AssemblyPolicy.explanation).font(.caption).frame(maxWidth:.infinity,alignment:.leading)}
                            .frame(height:72)
                    }
                }
                if let error=draft.error {Text(error).foregroundStyle(.red).font(.callout).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)}
                if draft.preparing || session.busy {
                    HStack {ProgressView(value:session.busy ? session.progress:draft.fraction);Text(session.busy ? session.jobTitle:"Preparing local input…").font(.caption)}
                }
            }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.frame(maxHeight:.infinity)
            Divider()
            HStack {
                Spacer()
                Button(waiting ? "Cancel Job" : draft.completed ? "Done":"Cancel") {
                    if session.busy {session.cancel()}else if draft.preparing {draft.cancel()}else if !draft.choosing {session.assemblySheet=nil}
                }.keyboardShortcut(.cancelAction).disabled(draft.choosing)
                if !draft.completed {Button(merging ? "Merge & Save" : moving ? "Move Pages":"Insert Pages"){Task{await commit()}}.keyboardShortcut(.defaultAction).disabled(!canCommit)}
            }
        }.padding(22).frame(width:640,height:merging ? 540:moving ? 240:blank ? 330:480)
        .fixedSize(horizontal:false,vertical:true)
        .interactiveDismissDisabled(waiting)
        .onDisappear{draft.cancel()}
    }
    private func commit() async {
        guard !committing else{return};committing=true;defer{committing=false}
        draft.error=nil
        do {
            if merging {
                guard let destination=draft.destination else{return}
                var protection: PDFProtection?
                if draft.inputs.contains(where: { $0.source.requiresProtection }) {
                    guard let window = session.documentWindow?.attachedSheet ?? NSApp.keyWindow else {
                        throw DocumentError.invalidCommand
                    }
                    protection = await PasswordDialogs.protection(window: window, confirmTitle: "Encrypt & Save")
                    guard protection != nil else { return }
                }
                try await session.mergePrepared(draft.inputs, to: destination, protection: protection)
                draft.completed = true
                session.assemblySheet=nil
                session.reviewPDFOutput(destination,kind:.merged,additionalSources:draft.inputs.compactMap{$0.source.original})
            } else {
                try session.validateTargetRevision(documentID:expectedID,revision:expectedRevision)
                if case .move(let ids,_)=mode {
                    let value=placement==2 ? session.pages.count:targetPosition!
                    try session.moveToPosition(ids:ids,position:value,after:placement != 0,expectedID:expectedID,expectedRevision:expectedRevision)
                } else {
                    let index=placement==2 ? session.pages.count:targetPosition!-1+(placement==1 ? 1:0)
                    var inputs=draft.inputs
                    if blank {
                        let size:CGSize
                        if blankKind==1 {size=CGSize(width:595.28,height:841.89)}else if blankKind==2 {size=CGSize(width:612,height:792)}else if let document=session.document,let page=document.page(at:session.currentPage-1) {
                            let box=page.bounds(for:.cropBox);size=page.rotation % 180 == 0 ? box.size:CGSize(width:box.height,height:box.width)
                        }else{throw DocumentError.invalidPDF}
                        inputs=try await draft.blank(size)
                    }
                    try await session.insertPrepared(inputs,at:index,expectedID:expectedID,expectedRevision:expectedRevision)
                }
            }
        } catch is CancellationError {draft.error="Cancelled. No working pages or previous destination were changed."}
        catch {draft.error=error.localizedDescription}
    }
}

private struct AssemblyPreview:View {
    let input:AssemblyInput
    @State private var image:ThumbnailImage?
    var body:some View {
        Group {if let image {Image(decorative:image.image,scale:2).resizable().scaledToFit()}else{Image(systemName:"doc").foregroundStyle(.secondary)}}
            .task(id:input.range) {
                image=nil
                guard let position=try? input.positions.first else{return}
                let key=ThumbnailKey(documentID:input.id,pageID:input.id,snapshot:input.source.snapshot,sourceIndex:position-1,rotation:input.pages[position-1].rotation)
                image=try? await ThumbnailRenderer.shared.render(key)
            }
    }
}
