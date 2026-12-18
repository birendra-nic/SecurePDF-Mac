import SwiftUI
import UniformTypeIdentifiers

@MainActor final class ImageCreateDraft:ObservableObject {
    @Published var frames:[ImageFrame]=[]
    @Published var busy=false
    @Published var choosing=false
    @Published var progress=0.0
    @Published var error:String?
    @Published var output:URL?
    private var inputs:[ImageInput]=[]
    private var token:WorkCancellation?
    var waiting:Bool{busy || choosing}
    deinit{token?.cancel();let roots=inputs.map(\.root);Task.detached{for root in roots{try? FileManager.default.removeItem(at:root)}}}
    func cancel(){token?.cancel()}
    func choose() async {
        guard !waiting else{return};choosing=true
        let panel=NSOpenPanel();panel.title="Add Images";panel.prompt="Add Images";panel.allowsMultipleSelection=true
        panel.allowedContentTypes=[.jpeg,.png,.tiff,.heic,UTType("public.heif") ?? .heic]
        let urls:[URL]=await withCheckedContinuation{c in panel.begin{c.resume(returning:$0 == .OK ? panel.urls:[])}}
        choosing=false;if !urls.isEmpty{await add(urls)}
    }
    func add(_ urls:[URL]) async {
        guard !waiting else{return};error=nil
        guard Set(frames.map(\.fileID)).count+urls.count<=ImagePDF.maximumFiles else{error="Use at most 200 image files and 1,000 total pages.";return}
        busy=true;progress=0;let token=WorkCancellation();self.token=token
        let oldBytes=inputs.reduce(0){$0+$1.bytes},oldPages=frames.count
        defer{busy=false;self.token=nil}
        do{
            let added=try await Task.detached{ () throws -> [ImageInput] in
                var added:[ImageInput]=[]
                do{
                    for (index,url) in urls.enumerated(){
                        try token.check()
                        do{added.append(try ImagePDF.prepare(url,cancellation:token))}
                        catch is CancellationError{throw CancellationError()}
                        catch{throw ImagePDF.failure("\(url.lastPathComponent): \(error.localizedDescription)")}
                        guard oldBytes+added.reduce(0,{$0+$1.bytes})<=ImagePDF.maximumBytes,oldPages+added.reduce(0,{$0+$1.frames.count})<=ImagePDF.maximumFrames else{throw ImagePDF.failure("Use at most 250 MiB of images and 1,000 total pages. Add fewer images or TIFF frames.")}
                        let value=Double(index+1)/Double(urls.count);Task{@MainActor in if self.token === token{self.progress=value}}
                    }
                    try token.check();return added
                }catch{for input in added{try? FileManager.default.removeItem(at:input.root)};throw error}
            }.value
            do{try token.check()}catch{Task.detached{for input in added{try? FileManager.default.removeItem(at:input.root)}};throw error}
            inputs.append(contentsOf:added);frames.append(contentsOf:added.flatMap(\.frames))
        }catch is CancellationError{error="Image preparation cancelled. Existing images and documents are unchanged."}
        catch{self.error=error.localizedDescription}
    }
    func move(_ id:UUID,before target:UUID){guard !waiting,id != target,let from=frames.firstIndex(where:{$0.id==id}),let to=frames.firstIndex(where:{$0.id==target}) else{return};let frame=frames.remove(at:from);frames.insert(frame,at:from<to ? to-1:to)}
    func moveToEnd(_ id:UUID){guard !waiting,let index=frames.firstIndex(where:{$0.id==id}) else{return};frames.append(frames.remove(at:index))}
    func acceptReorder(_ providers:[NSItemProvider],before target:UUID?)->Bool {
        guard !waiting,let provider=providers.first(where:{$0.canLoadObject(ofClass:NSString.self)}) else{return false}
        _=provider.loadObject(ofClass:NSString.self){value,_ in
            guard let text=value as? String,text.hasPrefix("securepdf-image:"),let id=UUID(uuidString:String(text.dropFirst("securepdf-image:".count))) else{return}
            Task{@MainActor in if let target{self.move(id,before:target)}else{self.moveToEnd(id)}}
        };return true
    }
    func step(_ id:UUID,up:Bool){guard !waiting,let index=frames.firstIndex(where:{$0.id==id}) else{return};let next=index+(up ? -1:1);guard frames.indices.contains(next) else{return};frames.swapAt(index,next)}
    func rotate(_ id:UUID){guard !waiting,let index=frames.firstIndex(where:{$0.id==id}) else{return};frames[index].rotation=(frames[index].rotation+90)%360}
    func remove(_ id:UUID){guard !waiting else{return};frames.removeAll{$0.id==id};let keep=Set(frames.map(\.fileID));let unused=inputs.filter{!($0.frames.contains{keep.contains($0.fileID)})};inputs.removeAll{input in unused.contains{$0.root==input.root}};Task.detached{for input in unused{try? FileManager.default.removeItem(at:input.root)}}}
    func create(options:ImagePDFOptions,protecting:[ProtectedSource]) async {
        guard !waiting,!frames.isEmpty else{return};choosing=true;error=nil
        let panel=NSSavePanel();panel.title="Create PDF from Images";panel.allowedContentTypes=[.pdf];panel.nameFieldStringValue="images-created.pdf"
        let target:URL?=await withCheckedContinuation{c in panel.begin{c.resume(returning:$0 == .OK ? panel.url:nil)}}
        choosing=false;guard let target else{return}
        busy=true;progress=0;let frames=self.frames,token=WorkCancellation();self.token=token
        let access=target.startAccessingSecurityScopedResource()
        defer{if access{target.stopAccessingSecurityScopedResource()};busy=false;self.token=nil}
        do{
            try await Task.detached{try ImagePDF.export(frames,options:options,to:target,protecting:protecting,cancellation:token,progress:{value in Task{@MainActor in if self.token === token{self.progress=value}}})}.value
            output=target
        }catch is CancellationError{error="Cancelled. No incomplete PDF was kept; the previous destination and source files are unchanged."}
        catch{self.error=error.localizedDescription}
    }
}

struct ImageCreateSheet:View {
    @ObservedObject var session:DocumentSession
    @StateObject private var draft=ImageCreateDraft()
    @State private var options=ImagePDFOptions()
    @State private var margin="18"
    @State private var dropTarget=false
    private var configured:ImagePDFOptions{var copy=options;copy.margin=Double(margin) ?? .nan;return copy}
    private var issue:String?{do{for frame in draft.frames{_ = try configured.pageSize(frame)};return nil}catch{return error.localizedDescription}}
    var body:some View {
        VStack(alignment:.leading,spacing:14){
            HStack{Label("Create PDF from Images",systemImage:"photo.on.rectangle.angled").font(.title2.bold());Spacer();Label("Offline",systemImage:"lock.shield").font(.caption)}
            if let output=draft.output{
                Label("PDF created and reopened for validation",systemImage:"checkmark.circle.fill").foregroundStyle(.green)
                Text("\(draft.frames.count) pages · \(output.lastPathComponent)")
                Text("Open it in the workspace to rotate, reorder, duplicate, print or use Save As. Existing unsaved edits are checked before switching documents.").font(.callout)
                Button("Show in Finder"){NSWorkspace.shared.activateFileViewerSelecting([output])}.help("Reveal the created PDF")
                Spacer()
            }else{
                HStack{
                    Button("Add Images…"){Task{await draft.choose()}}.help("Choose multiple JPG, PNG, TIFF or HEIC files from this Mac").disabled(draft.waiting)
                    Text("\(draft.frames.count) pages").foregroundStyle(.secondary).monospacedDigit()
                    Spacer();Text("Drag rows to reorder").font(.caption).foregroundStyle(.secondary)
                }
                ScrollView{LazyVStack(alignment:.leading,spacing:6){
                    ForEach(Array(draft.frames.enumerated()),id:\.element.id){index,frame in
                        HStack(spacing:10){
                            ImageCreatePreview(frame:frame).frame(width:50,height:60)
                            VStack(alignment:.leading,spacing:4){Text("\(index+1). \(frame.name)").lineLimit(1);Text("\(Int(frame.size.width)) × \(Int(frame.size.height)) px · rotation \(frame.rotation)°").font(.caption).foregroundStyle(.secondary)}
                            Spacer()
                            Button{draft.rotate(frame.id)}label:{Image(systemName:"rotate.right")}.help("Rotate this image 90° right").accessibilityLabel("Rotate image \(index+1)")
                            Button{draft.step(frame.id,up:true)}label:{Image(systemName:"arrow.up")}.disabled(index==0).help("Move this image earlier").accessibilityLabel("Move image \(index+1) earlier")
                            Button{draft.step(frame.id,up:false)}label:{Image(systemName:"arrow.down")}.disabled(index==draft.frames.count-1).help("Move this image later").accessibilityLabel("Move image \(index+1) later")
                            Button{draft.remove(frame.id)}label:{Image(systemName:"xmark")}.help("Remove this image; the source file is kept").accessibilityLabel("Remove image \(index+1)")
                        }.buttonStyle(.borderless).padding(.vertical,4).disabled(draft.waiting)
                        .onDrag{guard !draft.waiting else{return NSItemProvider()};return NSItemProvider(object:("securepdf-image:"+frame.id.uuidString) as NSString)}
                        .onDrop(of:[.text],isTargeted:nil){providers in
                            draft.acceptReorder(providers,before:frame.id)
                        }
                    }
                    if !draft.frames.isEmpty{Text("Drop a row here to move it to the end").font(.caption).foregroundStyle(.secondary).frame(maxWidth:.infinity,minHeight:30).onDrop(of:[.text],isTargeted:nil){draft.acceptReorder($0,before:nil)}}
                }.padding(8)}.background(Color(nsColor:.controlBackgroundColor)).clipShape(RoundedRectangle(cornerRadius:8)).frame(minHeight:190,maxHeight:.infinity)
                    .overlay{if draft.frames.isEmpty{Text("Drop JPG, PNG, TIFF or HEIC files here\nTIFF frames become separate pages").multilineTextAlignment(.center).foregroundStyle(.secondary).allowsHitTesting(false)}}
                Grid(alignment:.leading,horizontalSpacing:20,verticalSpacing:10){
                    GridRow{Text("Paper");Picker("Paper",selection:$options.paper){ForEach(ImagePaper.allCases,id:\.self){Text($0.rawValue)}}.labelsHidden();Text("Orientation");Picker("Orientation",selection:$options.orientation){ForEach(ImageOrientation.allCases,id:\.self){Text($0.rawValue)}}.labelsHidden()}
                    GridRow{Text("Placement");Picker("Placement",selection:$options.fit){ForEach(ImageFit.allCases,id:\.self){Text($0.rawValue)}}.labelsHidden();Text("Margin (pt)");TextField("18",text:$margin).textFieldStyle(.roundedBorder).frame(width:80).accessibilityLabel("Image PDF margin in points").help("0–144 points; 72 points = 1 inch")}
                    GridRow{Text("Quality");Picker("Quality",selection:$options.quality){ForEach(ImageQuality.allCases,id:\.self){Text($0.rawValue)}}.labelsHidden();Text("72 pt = 1 inch").font(.caption).foregroundStyle(.secondary)}
                }.disabled(draft.waiting)
                Text("HEIC uses the primary photo with EXIF orientation; auxiliary/depth images are excluded. All TIFF frames are included. Images are converted to SDR sRGB on white; Fill crops edges. Quality limits resolution (max 4,096 px per side) and JPEG compression. Text in images is not made searchable.").font(.caption).foregroundStyle(.secondary)
                if let issue{Text(issue).font(.callout).foregroundStyle(.red)}
                if let error=draft.error{Text(error).foregroundStyle(.red).font(.callout).textSelection(.enabled)}
                if draft.busy{HStack{ProgressView(value:draft.progress);Text("Processing local images…").font(.caption)}}
            }
            Divider()
            HStack{Button(draft.busy ? "Cancel Job":draft.output == nil ? "Cancel":"Done"){
                if draft.busy{draft.cancel()}else{session.imageCreatePresented=false}
            }.keyboardShortcut(.cancelAction).disabled(draft.choosing);Spacer()
                if let output=draft.output{Button("Open in Workspace"){session.createdImagePDF=output;session.imageCreatePresented=false}.keyboardShortcut(.defaultAction)}
                else{Button("Create PDF…"){Task{await draft.create(options:configured,protecting:[session.sourceReference].compactMap{$0})}}.keyboardShortcut(.defaultAction).disabled(draft.waiting || draft.frames.isEmpty || issue != nil)}
            }
        }.padding(22).frame(width:740,height:650).interactiveDismissDisabled(draft.waiting)
            .background(dropTarget ? Color.accentColor.opacity(0.08):Color.clear)
            .onDrop(of:[.fileURL],isTargeted:$dropTarget){providers in
                guard !draft.waiting else{return false}
                Task{
                    var urls:[URL]=[]
                    for provider in providers{let url:URL?=await withCheckedContinuation{c in _=provider.loadObject(ofClass:URL.self){url,_ in c.resume(returning:url)}};if let url{urls.append(url)}}
                    if !urls.isEmpty{await draft.add(urls)}
                };return true
            }
    }
}
struct ImageCreatePreview:View {
    let frame:ImageFrame
    @State private var image:NSImage?
    var body:some View{
        Group{if let image{Image(nsImage:image).resizable().scaledToFit()}else{Image(systemName:"photo").foregroundStyle(.secondary)}}
            .rotationEffect(.degrees(Double(frame.rotation)))
            .task(id:frame.id){
                let cg=await ImagePreviewRenderer.shared.render(frame)
                if !Task.isCancelled,let cg{image=NSImage(cgImage:cg,size:.zero)}
            }.accessibilityLabel("Image preview for \(frame.name)")
    }
}

actor ImagePreviewRenderer {
    static let shared=ImagePreviewRenderer()
    func render(_ frame:ImageFrame)->CGImage?{autoreleasepool{try? ImagePDF.decode(frame,edge:120)}}
}
