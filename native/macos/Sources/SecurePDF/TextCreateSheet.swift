import SwiftUI
import PDFKit
import UniformTypeIdentifiers

@MainActor final class TextCreateDraft:ObservableObject {
    @Published var input:TextInput?
    @Published var busy=false
    @Published var choosing=false
    @Published var fraction=0.0
    @Published var error:String?
    @Published var output:URL?
    @Published var preview:NSImage?
    @Published var pageCount:Int?
    private var source:URL?
    private var assetFolder:URL?
    private var token:WorkCancellation?
    var waiting:Bool{busy || choosing}
    func cancel(){token?.cancel()}
    func invalidatePreview(){if preview != nil{preview=nil};if pageCount != nil{pageCount=nil}}
    func choose()async{
        guard !waiting else{return};choosing=true
        let panel=NSOpenPanel();panel.title="Choose Text, RTF or HTML";panel.allowedContentTypes=[.plainText,.rtf,.html];panel.allowsMultipleSelection=false
        let url:URL?=await withCheckedContinuation{c in panel.begin{c.resume(returning:$0 == .OK ? panel.url:nil)}}
        choosing=false;guard let url else{return};await load(url)
    }
    func chooseAssets()async{
        guard !waiting,source != nil else{return};choosing=true
        let panel=NSOpenPanel();panel.title="Choose Local HTML Asset Folder";panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.prompt="Use Folder"
        panel.message="Only relative files inside this folder are allowed. Remote/absolute paths and folder escapes stay blocked."
        let url:URL?=await withCheckedContinuation{c in panel.begin{c.resume(returning:$0 == .OK ? panel.url:nil)}}
        choosing=false;if let url,let source{assetFolder=url;await load(source)}
    }
    func load(_ url:URL)async{
        guard !waiting else{return};busy=true;error=nil;let token=WorkCancellation();self.token=token;let assets=source == url ? assetFolder:nil
        defer{busy=false;self.token=nil}
        do{
            let loaded=try await Task.detached{try TextPDF.load(url,assetFolder:assets,cancellation:token)}.value
            try token.check();input=loaded;source=url;assetFolder=assets;output=nil;preview=nil;pageCount=nil
        }catch is CancellationError{error="Import cancelled. The open document is unchanged."}
        catch{self.error=error.localizedDescription}
    }
    func make(options:TextPDFOptions,protecting:[ProtectedSource],previewOnly:Bool)async{
        guard !waiting,let input else{return};error=nil
        var destination:URL?,temporary:URL?
        if previewOnly{do{let root=try SecureFileAccess.workspace();temporary=root;destination=root.appendingPathComponent("preview.pdf")}catch{self.error=error.localizedDescription;return}}
        else{
            choosing=true;let panel=NSSavePanel();panel.title="Create PDF from Text or HTML";panel.allowedContentTypes=[.pdf];panel.nameFieldStringValue=(input.name as NSString).deletingPathExtension+"-created.pdf"
            destination=await withCheckedContinuation{c in panel.begin{c.resume(returning:$0 == .OK ? panel.url:nil)}};choosing=false
        }
        guard let destination else{return};busy=true;fraction=0;let token=WorkCancellation();self.token=token
        let access=destination.startAccessingSecurityScopedResource()
        defer{if access{destination.stopAccessingSecurityScopedResource()};busy=false;self.token=nil;if let temporary{Task.detached{try? FileManager.default.removeItem(at:temporary)}}}
        do{
            let count=try await Task.detached{try TextPDF.export(input,options:options,to:destination,protecting:protecting,cancellation:token,progress:{value in Task{@MainActor in if self.token === token{self.fraction=value}}})}.value
            if previewOnly{
                let image=await Task.detached{PDFDocument(url:destination)?.page(at:0)?.thumbnail(of:CGSize(width:280,height:360),for:.mediaBox).cgImage(forProposedRect:nil,context:nil,hints:nil)}.value
                preview=image.map{NSImage(cgImage:$0,size:.zero)};pageCount=count
            }else{output=destination;pageCount=count}
        }catch is CancellationError{error="Cancelled. Source, open document and previous destination are unchanged; no incomplete PDF was kept."}
        catch{self.error=error.localizedDescription}
    }
}

struct TextCreateSheet:View {
    @ObservedObject var session:DocumentSession
    @StateObject private var draft=TextCreateDraft()
    @State private var options=TextPDFOptions()
    @State private var margin="36"
    @State private var size="12"
    private var configured:TextPDFOptions{var value=options;value.margin=Double(margin) ?? .nan;value.size=Double(size) ?? .nan;return value}
    private var issue:String?{do{try configured.validate();return nil}catch{return error.localizedDescription}}
    private var fonts:[String]{["Helvetica","Times New Roman","Menlo","Kohinoor Devanagari"].filter{$0=="System" || NSFont(name:$0,size:12) != nil}}
    var body:some View{
        VStack(alignment:.leading,spacing:14){
            HStack{Label("Create PDF from Text or HTML",systemImage:"doc.text").font(.title2.bold());Spacer();Label("Offline",systemImage:"lock.shield").font(.caption)}
            if let output=draft.output{
                Label("Selectable PDF created and reopened",systemImage:"checkmark.circle.fill").foregroundStyle(.green)
                Text("\(draft.pageCount ?? 0) pages · \(output.lastPathComponent)")
                Text("Open in Workspace uses the normal document, thumbnails, search and Undo/Redo model. Unsaved changes are checked before switching.").font(.callout)
                Button("Show in Finder"){NSWorkspace.shared.activateFileViewerSelecting([output])};Spacer()
            }else{
                HStack{Button("Choose TXT / RTF / HTML…"){Task{await draft.choose()}}.help("Choose an existing local TXT, RTF, HTML or HTM file").disabled(draft.waiting);Text(draft.input?.name ?? "No file selected").lineLimit(1);Spacer()}
                HStack(alignment:.top,spacing:20){
                    VStack(alignment:.leading,spacing:12){
                        if let input=draft.input{
                            Text("\(input.content.length) text units · \(input.assets.count) local images").font(.caption).foregroundStyle(.secondary)
                            ScrollView{Text(String(input.content.string.prefix(1200))).font(.system(size:12)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)}.frame(height:120).padding(8).background(Color(nsColor:.controlBackgroundColor)).clipShape(RoundedRectangle(cornerRadius:8))
                            Button("Choose HTML Asset Folder…"){Task{await draft.chooseAssets()}}.disabled(draft.waiting || !["html","htm"].contains((input.name as NSString).pathExtension.lowercased())).help("Grant access to the folder containing relative local images/stylesheets, then reload")
                            DisclosureGroup("Import report (\(input.notices.count))"){
                                ScrollView{VStack(alignment:.leading,spacing:6){ForEach(input.notices,id:\.self){Text("• "+$0.message).font(.caption).textSelection(.enabled)}}.frame(maxWidth:.infinity,alignment:.leading)}.frame(height:90)
                            }
                        }else{Text("Choose a local document. Hindi/English and Unicode stay selectable; long paragraphs wrap across pages. Remote HTML resources and scripts are blocked.").foregroundStyle(.secondary)}
                    }.frame(maxWidth:.infinity,alignment:.leading)
                    VStack(spacing:8){
                        if let preview=draft.preview{Image(nsImage:preview).resizable().scaledToFit().frame(width:180,height:235).shadow(radius:2)}else{Image(systemName:"doc.text").font(.system(size:70)).foregroundStyle(.tertiary).frame(width:180,height:235)}
                        Text(draft.pageCount.map{"\($0) pages · first page preview"} ?? "Update preview after option changes").font(.caption).foregroundStyle(.secondary)
                        Button("Update Preview"){Task{await draft.make(options:configured,protecting:[],previewOnly:true)}}.disabled(draft.waiting || draft.input==nil || issue != nil).help("Recalculate page count and render the first page using these options")
                    }
                }.frame(height:300)
                Grid(alignment:.leading,horizontalSpacing:20,verticalSpacing:10){
                    GridRow{Text("Paper");Picker("Paper",selection:$options.paper){Text("A4").tag(ImagePaper.a4);Text("US Letter").tag(ImagePaper.letter)}.labelsHidden();Toggle("Landscape",isOn:$options.landscape)}
                    GridRow{Text("Font");Picker("Font",selection:$options.font){ForEach(fonts,id:\.self){Text($0)}}.labelsHidden();HStack{Text("Size (pt)");TextField("12",text:$size).frame(width:55).textFieldStyle(.roundedBorder).accessibilityLabel("Text font size")}}
                    GridRow{Text("Margins (pt)");TextField("36",text:$margin).frame(width:90).textFieldStyle(.roundedBorder).accessibilityLabel("Text PDF margins");Picker("Line spacing",selection:$options.spacing){Text("Single").tag(1.0);Text("Comfortable").tag(1.2);Text("1.5 lines").tag(1.5);Text("Double").tag(2.0)}}
                    GridRow{Toggle("Page numbers",isOn:$options.pageNumbers);Toggle("Wrap at words",isOn:$options.wrapWords)}
                }.disabled(draft.waiting)
                Text("Explicit text form-feeds and supported HTML page-break rules start new pages. HTML uses a safe native subset; review the import report for blocked/missing images/fonts and unsupported layout. 72 points = 1 inch.").font(.caption).foregroundStyle(.secondary)
                if let issue{Text(issue).font(.caption).foregroundStyle(.red)}
                if let error=draft.error{Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)}
                if draft.busy{ProgressView(value:draft.fraction)}
            }
            Divider()
            HStack{Button(draft.busy ? "Cancel Job":draft.output == nil ? "Cancel":"Done"){if draft.busy{draft.cancel()}else{session.textCreatePresented=false}}.keyboardShortcut(.cancelAction).disabled(draft.choosing);Spacer()
                if let output=draft.output{Button("Open in Workspace"){session.createdTextPDF=output;session.textCreatePresented=false}.keyboardShortcut(.defaultAction)}
                else{Button("Create PDF…"){Task{await draft.make(options:configured,protecting:[session.sourceReference].compactMap{$0},previewOnly:false)}}.keyboardShortcut(.defaultAction).disabled(draft.waiting || draft.input==nil || issue != nil)}
            }
        }.padding(22).frame(width:760,height:740).interactiveDismissDisabled(draft.waiting)
            .onChange(of:options){_ in draft.invalidatePreview()}
            .onChange(of:margin){_ in draft.invalidatePreview()}
            .onChange(of:size){_ in draft.invalidatePreview()}
    }
}
