import SwiftUI
import PDFKit
import UniformTypeIdentifiers

@MainActor final class OfficeCreateDraft:ObservableObject{
    @Published var capability:OfficeCapability?
    @Published var source:URL?
    @Published var busy=false
    @Published var choosing=false
    @Published var fraction=0.0
    @Published var checking=false
    @Published var error:String?
    @Published var output:URL?
    @Published var result:OfficeConversionResult?
    @Published var missingFonts:[String]=[]
    private var token:WorkCancellation?
    private var job:EngineJob?
    var waiting:Bool{busy || choosing || checking}
    var phase:String{fraction<0.1 ? "Preparing a protected copy…":fraction<0.2 ? "Resolving local document fonts…":fraction<0.7 ? "Rendering with LibreOffice offline…":"Reopening and validating output…"}
    func cancel(){token?.cancel();job?.cancel()}
    func refresh()async{
        guard !waiting else{return};checking=true;let job=EngineJob();self.job=job
        defer{checking=false;self.job=nil}
        capability=await Task.detached{OfficePDF.capability(job:job)}.value
    }
    func choose()async{
        guard !waiting else{return};choosing=true;defer{choosing=false}
        let panel=NSOpenPanel();panel.title="Choose an Office Document";panel.allowsMultipleSelection=false
        panel.allowedContentTypes=OfficePDF.formats.compactMap{UTType(filenameExtension:$0)}
        if let url=await withCheckedContinuation({c in panel.begin{c.resume(returning:$0 == .OK ? panel.url:nil)}}){source=url;error=nil;output=nil;result=nil;missingFonts=[]}
    }
    func create(protecting:[ProtectedSource])async{
        guard !waiting,let source,let capability,capability.available,let provider=capability.provider else{return}
        error=nil;choosing=true
        let panel=NSSavePanel();panel.title="Create PDF from Office File";panel.allowedContentTypes=[.pdf]
        panel.nameFieldStringValue=source.deletingPathExtension().lastPathComponent+"-converted.pdf"
        let destination:URL?=await withCheckedContinuation{c in panel.begin{c.resume(returning:$0 == .OK ? panel.url:nil)}}
        choosing=false;guard let destination else{return}
        busy=true;fraction=0;let token=WorkCancellation(),job=EngineJob();self.token=token;self.job=job
        let access=destination.startAccessingSecurityScopedResource()
        defer{if access{destination.stopAccessingSecurityScopedResource()};busy=false;self.token=nil;self.job=nil}
        do{
            let result=try await withTaskCancellationHandler(operation:{try await Task.detached{
                try OfficePDF.convert(source,to:destination,provider:provider,protecting:protecting,cancellation:token,job:job,progress:{p in Task{@MainActor in if self.token === token{self.fraction=max(self.fraction,p)}}})
            }.value},onCancel:{token.cancel();job.cancel()})
            self.result=result;output=destination
            missingFonts=result.missingFonts
        }catch is CancellationError{error="Cancelled. Source, current document and previous destination are unchanged; no incomplete PDF was kept."}
        catch{self.error=error.localizedDescription}
    }
}

struct OfficeCreateSheet:View{
    @ObservedObject var session:DocumentSession
    @StateObject private var draft=OfficeCreateDraft()
    private var protection:[ProtectedSource]{session.protectedOfficeInputs}
    var body:some View{
        VStack(alignment:.leading,spacing:18){
            HStack{Label("Create PDF from Office File",systemImage:"doc.richtext").font(.title2.bold());Spacer();Label("Offline",systemImage:"lock.shield").font(.caption)}
            ScrollView{VStack(alignment:.leading,spacing:16){
            if let output=draft.output,let result=draft.result{
                Label("PDF created and reopened",systemImage:"checkmark.circle.fill").foregroundStyle(.green)
                Text("\(result.format) → PDF · \(result.pageCount) pages · \(output.lastPathComponent)").textSelection(.enabled)
                DisclosureGroup("Conversion details"){VStack(alignment:.leading,spacing:10){
                Text("Review the PDF before sharing. LibreOffice may substitute fonts or lay out complex Office features differently. The Office source and previous workspace are preserved. SecurePDF uses local ActualText-aware search and preserves original page text/font resources when saving edits. Native macOS text copy and other viewers may still interpret complex Hindi differently. Review the saved copy; keep the converted original.").font(.callout)
                if !draft.missingFonts.isEmpty{Label("Fonts substituted",systemImage:"exclamationmark.triangle").foregroundStyle(.orange);ScrollView{Text(draft.missingFonts.joined(separator:", ")).font(.caption).textSelection(.enabled)}.frame(maxHeight:65);Text("These fonts were not found in the registered or local Office font libraries. A local substitute was used; the PDF was still created.").font(.caption)}
                if !result.availableFonts.isEmpty{Text("Local fonts available: "+result.availableFonts.joined(separator:", ")).font(.caption).textSelection(.enabled)}
                if result.features.contains("packageSignatures"){Text("The source signature is unchanged. The exported PDF is a separate document.").font(.caption)}
                if result.features.contains("linkedData"){Text("Linked content uses stored values and previews; no external data was refreshed.").font(.caption)}
                if result.features.contains("macros"){Text("Stored document content was rendered without running macros.").font(.caption)}
                }}
                Button("Show in Finder"){NSWorkspace.shared.activateFileViewerSelecting([output])}.help("Reveal the completed PDF in Finder")
                Spacer()
            }else{
                GroupBox{
                    VStack(alignment:.leading,spacing:8){
                        HStack{Image(systemName:draft.capability?.available==true ? "checkmark.circle.fill":"info.circle").foregroundStyle(draft.capability?.available==true ? .green:.secondary);Text("LibreOffice · native Office layout engine").font(.headline);Spacer();Button("Refresh Provider"){Task{await draft.refresh()}}.disabled(draft.waiting).help("Check the locally installed or bundled LibreOffice engine")}
                        if draft.checking{ProgressView("Checking offline provider…").controlSize(.small)}
                        else if let c=draft.capability{if !c.version.isEmpty{Text(c.version.split(separator:" ").prefix(2).joined(separator:" ")).font(.caption).textSelection(.enabled)};Text(c.message).font(.callout).foregroundStyle(c.available ? .secondary:.primary)}
                    }.frame(maxWidth:.infinity,alignment:.leading).padding(5)
                }
                HStack{Button("Choose DOCX / XLSX / PPTX…"){Task{await draft.choose()}}.disabled(draft.waiting).help("Choose one local Word, Excel or PowerPoint Open XML file");Spacer()}
                HStack(alignment:.top){Image(systemName:"doc.richtext").font(.system(size:36)).foregroundStyle(.secondary);VStack(alignment:.leading,spacing:5){Text(draft.source?.lastPathComponent ?? "No Office file selected").font(.headline).lineLimit(2);Text(draft.source.map{"Format: \($0.pathExtension.uppercased()) → PDF"} ?? "Supported: DOCX · XLSX · PPTX").font(.caption).foregroundStyle(.secondary)}}.padding(12).frame(maxWidth:.infinity,alignment:.leading).background(Color(nsColor:.controlBackgroundColor)).clipShape(RoundedRectangle(cornerRadius:10))
                Text("Word tables and page layout, Excel print areas/scaling, and PowerPoint slides are rendered by LibreOffice. Fonts must be installed locally. Fidelity depends on the document; this is not plain-text extraction.").font(.callout)
                Text("50 MiB input · 1,000 PDF pages · approximately 3-minute conversion limit. Document content and available embedded previews are rendered locally. Macros are not run; linked data is not refreshed. Originals are preserved. No automatic downloads.").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                if draft.busy{HStack{ProgressView().controlSize(.small);Text(draft.phase)};ProgressView(value:draft.fraction).accessibilityLabel("Office conversion progress")}
                if let error=draft.error{ScrollView{Text(error).foregroundStyle(.red).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)}.frame(maxHeight:90)}
            }
            }.frame(maxWidth:.infinity,alignment:.leading)}
            Divider()
            HStack{Button(draft.busy || draft.checking ? "Cancel Job":draft.output==nil ? "Cancel":"Done"){if draft.busy || draft.checking{draft.cancel()}else{session.officeCreatePresented=false}}.keyboardShortcut(.cancelAction).disabled(draft.choosing);Spacer()
                if let output=draft.output{Button("Open in Workspace"){session.createdOfficePDF=output;session.officeCreatePresented=false}.keyboardShortcut(.defaultAction)}
                else{Button("Create PDF…"){Task{await draft.create(protecting:protection)}}.keyboardShortcut(.defaultAction).disabled(draft.waiting || draft.source==nil || draft.capability?.available != true).help("Render the Office file locally, validate the PDF and save atomically")}
            }
        }.padding(22).frame(width:650,height:540).interactiveDismissDisabled(draft.waiting).task{await draft.refresh()}
    }
}
