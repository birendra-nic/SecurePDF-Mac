import SwiftUI
import AppKit

struct SplitExtractSheet:View {
    @ObservedObject var session:DocumentSession
    let extracting:Bool
    @State private var scope:Int
    @State private var range:String
    @State private var style=0
    @State private var every="2"
    @State private var groups="1-3;4-6"
    @State private var choosing=false
    @State private var running=false
    @State private var error:String?
    @State private var report:SplitReport?
    @State private var folder:URL?
    @State private var extracted:URL?
    @State private var expectedID:UUID?
    @State private var expectedRevision:UInt64
    @State private var selected:[Int]
    init(session:DocumentSession,extracting:Bool) {
        self.session=session;self.extracting=extracting
        let selected=session.selectedPositions
        _selected=State(initialValue:selected);_expectedID=State(initialValue:session.documentID);_expectedRevision=State(initialValue:session.revision)
        _scope=State(initialValue:selected.isEmpty ? 1:0)
        _range=State(initialValue:selected.isEmpty ? "1-\(session.pages.count)":PageRanges.summary(selected))
        _groups=State(initialValue:session.pages.count>3 ? "1-3;4-\(session.pages.count)":"1-\(session.pages.count)")
    }
    private var waiting:Bool{choosing || running || session.busy}
    private var stem:String{(session.name as NSString).deletingPathExtension}
    private func positions() throws -> [Int] {
        if scope==0 {try SplitPlan.validate(selected,count:session.pages.count);return selected}
        if scope==1 {return Array(1...session.pages.count)}
        return try PageRanges.parse(range,count:session.pages.count)
    }
    private func plan() throws -> SplitPlan {
        if style==2 {return try SplitPlan.ranges(groups,stem:stem,count:session.pages.count)}
        let values=try positions()
        if style==0{return try SplitPlan.individual(values,stem:stem,count:session.pages.count)}
        return try SplitPlan.every(Int(every.trimmingCharacters(in:.whitespacesAndNewlines)) ?? 0,positions:values,stem:stem,count:session.pages.count)
    }
    private var issue:String? {
        do {
            try session.validateTargetRevision(documentID:expectedID,revision:expectedRevision)
            try session.requireStructuralSupport()
            if extracting {_ = try positions()}else{
                if session.requiresProtectedPageOutput { throw PDFSecurityError.protectionRequired }
                _ = try plan()
            }
            return nil
        }catch{return error.localizedDescription}
    }
    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            HStack{Text(extracting ? "Extract Pages":"Split PDF").font(.title2.bold());Spacer();Label("Offline",systemImage:"lock.shield").font(.caption)}
            ScrollView {
                VStack(alignment:.leading,spacing:14) {
                    if let report,let folder {
                        Label(report.cancelled ? "Split cancelled":report.failure == nil ? "Split complete":"Split stopped",systemImage:report.cancelled || report.failure != nil ? "exclamationmark.circle":"checkmark.circle")
                        Text(report.summary).textSelection(.enabled)
                        Text("Output folder: \(folder.path)").font(.caption).textSelection(.enabled)
                        Button("Show Folder"){NSWorkspace.shared.open(folder)}.help("Open the output folder in Finder")
                        LazyVStack(alignment:.leading,spacing:8) {
                        ForEach((try? plan().outputs) ?? [],id:\.filename){output in
                            HStack{Image(systemName:report.completed.contains(output.filename) ? "checkmark.circle.fill":report.failedFile==output.filename ? "xmark.circle":"clock");Text(output.filename);Spacer();Text("Pages \(PageRanges.summary(output.positions))").foregroundStyle(.secondary)
                                if report.completed.contains(output.filename) {
                                    Button("Review") {dismiss();session.reviewPDFOutput(folder.appendingPathComponent(output.filename),kind:.extracted)}
                                        .help("Open this completed PDF in a new tab")
                                }
                            }.font(.caption)
                        }
                        }
                    }else if let extracted {
                        Label("Extracted PDF saved and validated",systemImage:"checkmark.circle")
                        Text(extracted.lastPathComponent)
                        Text("The working document, selected pages and saved state are unchanged.").font(.callout)
                        Button("Show in Finder"){NSWorkspace.shared.activateFileViewerSelecting([extracted])}
                    }else {
                        if !extracting {
                            Picker("Output",selection:$style){Text("Individual page PDFs").tag(0);Text("Every N pages").tag(1);Text("Custom range groups").tag(2)}.pickerStyle(.radioGroup)
                                .help("Choose one page per PDF, groups of N pages, or explicit range groups")
                        }
                        if extracting || style != 2 {
                            Picker("Pages",selection:$scope){Text("Selected pages (\(selected.count))").tag(0).disabled(selected.isEmpty);Text("All pages (\(session.pages.count))").tag(1);Text("Page range…").tag(2)}
                            if scope==2 {TextField("1-3,5,8-10",text:$range).textFieldStyle(.roundedBorder).accessibilityLabel("Pages to export").help("Use current page positions; duplicates normalize into document order")}
                        }else {
                            TextField("1-3;5;8-10",text:$groups).textFieldStyle(.roundedBorder).accessibilityLabel("Split range groups")
                            Text("Separate output PDFs with a semicolon: 1-3;5;8-10. Each group can contain commas. Overlapping groups are rejected; pages and groups use document order.").font(.caption).foregroundStyle(.secondary)
                        }
                        if !extracting && style==1 {HStack{Text("Pages per PDF");TextField("2",text:$every).frame(width:70).textFieldStyle(.roundedBorder).accessibilityLabel("Pages per split PDF")};Text("Groups follow the chosen page positions; the final PDF may contain fewer pages.").font(.caption).foregroundStyle(.secondary)}
                        if let issue {Text(issue).foregroundStyle(.red).font(.callout).fixedSize(horizontal:false,vertical:true)}
                        else if extracting,let positions=try? positions(){Text("\(positions.count) pages → one new PDF").font(.headline)}
                        else if let plan=try? plan(){
                            Text("\(plan.pageCount) pages → \(plan.outputs.count) PDFs").font(.headline)
                            ForEach(Array(plan.outputs.prefix(12)),id:\.filename){output in Text("\(output.filename) · Pages \(PageRanges.summary(output.positions))").font(.caption)}
                            if plan.outputs.count>12{Text("…and \(plan.outputs.count-12) more files").font(.caption).foregroundStyle(.secondary)}
                        }
                        Text(extracting ? "Creates a separate PDF without removing pages. The original and working document stay unchanged." : "Existing output filenames stop the entire job before writing. Completed PDFs are kept if a later file fails or you cancel; remaining files are reported.").font(.callout)
                        Text("Page restructuring and edits invalidate digital signatures. Unmodified whole-document copies retain source bytes. Unsupported forms/bookmarks/actions are blocked by the tested preservation policy.").font(.caption).foregroundStyle(.secondary)
                        if let error{Text(error).foregroundStyle(.red).textSelection(.enabled)}
                    }
                }.frame(maxWidth:.infinity,alignment:.leading).disabled(waiting)
            }
            if session.busy {HStack{ProgressView(value:session.progress);Text(session.jobTitle).font(.caption)}}
            Divider()
            HStack{Spacer();Button(waiting ? "Cancel Job":report != nil || extracted != nil ? "Done":"Cancel"){
                if session.busy{session.cancel()}else if !waiting{dismiss()}
            }.keyboardShortcut(.cancelAction).disabled(choosing)
                if report==nil && extracted==nil {Button(extracting ? "Save Extracted PDF…":"Choose Output Folder…"){Task{await run()}}.keyboardShortcut(.defaultAction).disabled(waiting || issue != nil)}
            }
        }.padding(22).frame(width:620,height:560).interactiveDismissDisabled(waiting)
    }
    private func dismiss(){if extracting{session.extractPresented=false}else{session.splitPresented=false}}
    private func run() async {
        guard !waiting,issue==nil else{return};running=true;choosing=true;error=nil
        defer{running=false;choosing=false}
        do {
            if extracting {
                var protection: PDFProtection?
                if session.requiresProtectedPageOutput {
                    guard let window = session.documentWindow?.attachedSheet ?? NSApp.keyWindow else {
                        throw DocumentError.invalidCommand
                    }
                    protection = await PasswordDialogs.protection(window: window)
                    guard protection != nil else { return }
                }
                let values=try positions(),panel=NSSavePanel();panel.allowedContentTypes=[.pdf];panel.nameFieldStringValue="\(stem)-extracted.pdf"
                let destination:URL?=await withCheckedContinuation{c in panel.begin{c.resume(returning:$0 == .OK ? panel.url:nil)}}
                choosing=false;guard let destination else{return}
                try session.validateTargetRevision(documentID:expectedID,revision:expectedRevision)
                try await session.exportPagePositions(values,to:destination,protection:protection);extracted=destination
                dismiss();session.reviewPDFOutput(destination,kind:.extracted)
            }else {
                let plan=try plan(),panel=NSOpenPanel();panel.delegate=nil;panel.allowedContentTypes=[];panel.allowsMultipleSelection=false
                panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.canCreateDirectories=true;panel.prompt="Choose Output Folder"
                panel.message="No files will be overwritten. Choose a folder without the previewed filenames."
                let destination:URL?=await withCheckedContinuation{c in panel.begin{c.resume(returning:$0 == .OK ? panel.url:nil)}}
                choosing=false;guard let destination else{return}
                try session.validateTargetRevision(documentID:expectedID,revision:expectedRevision)
                folder=destination;report=try await session.splitDocument(plan:plan,folder:destination)
                if plan.outputs.count==1,let report,!report.cancelled,report.failure==nil,
                   let filename=report.completed.first {
                    dismiss();session.reviewPDFOutput(destination.appendingPathComponent(filename),kind:.extracted)
                }
            }
        }catch is CancellationError{error="Cancelled. The working document, source and previous destination are unchanged."}
        catch{self.error=error.localizedDescription}
    }
}
