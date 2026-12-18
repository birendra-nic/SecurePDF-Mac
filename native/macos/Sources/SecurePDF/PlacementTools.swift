import SwiftUI
import PDFKit
import UniformTypeIdentifiers

@MainActor extension DocumentSession {
    func beginPlacement(_ kind:DrawingAnnotation.DrawingKind){
        stopExistingTextMode()
        guard !editingBlocked,kind.isPlacement,let documentID,pages.indices.contains(currentPage-1),let page=document?.page(at:currentPage-1) else{return}
        placementToolsVisible=true;basicAnnotationToolsVisible=false;drawingToolsVisible=false
        placementEditor=PlacementDraft(documentID:documentID,revision:revision,pageID:pages[currentPage-1].id,kind:kind,crop:page.bounds(for:.cropBox),original:nil)
    }
    func editSelectedPlacement(){
        guard !editingBlocked,let documentID,let target=selectedDrawing,let model=selectedDrawingModel,model.kind.isPlacement,let index=pages.firstIndex(where:{$0.id==target.pageID}),let page=document?.page(at:index) else{return}
        if let recipe=model.placement?.decoration{goToPage(id:target.pageID);beginDecoration(recipe.kind);return}
        placementToolsVisible=true;basicAnnotationToolsVisible=false;drawingToolsVisible=false
        placementEditor=PlacementDraft(documentID:documentID,revision:revision,pageID:target.pageID,kind:model.kind,crop:page.bounds(for:.cropBox),original:model)
    }
}
struct PlacementTools:View {
    @ObservedObject var session:DocumentSession
    var body:some View{
        VStack(alignment:.leading,spacing:8){
            HStack{
                Button{session.beginPlacement(.addedText)}label:{Label("Add Text",systemImage:"text.badge.plus")}.help("Add a new text box; existing PDF text is unchanged")
                Button{session.beginPlacement(.image)}label:{Label("Add Image",systemImage:"photo")}.help("Place a local JPG, PNG, TIFF or HEIC; transparent pixels are preserved")
                Button{session.beginPlacement(.visualSignature)}label:{Label("Visual Signature",systemImage:"signature")}.help("Draw or import a visual signature; this does not digitally sign the PDF")
                Spacer(minLength:4)
                Button{session.drawingTool = .select}label:{Label("Select",systemImage:"cursorarrow")}.help("Select an owned annotation; drag to move and drag a corner to resize")
            }.controlSize(.small)
            if session.selectedDrawingModel?.kind.isPlacement==true{
                HStack{
                    Text("Selected: \(session.selectedDrawingModel!.kind.title)").font(.caption)
                    Button("Edit Placement…"){session.editSelectedPlacement()}.help("Edit text/font/color or image size/aspect ratio; changes are one Undo operation")
                    Spacer()
                    Button("Delete Placement",role:.destructive){session.deleteDrawing()}.help("Remove this placement; Undo restores it")
                }.controlSize(.small)
            }
            Text(session.drawingTool == .select ? "Select mode · drag to move · drag a corner to resize · double-click to edit · Escape returns to reading":"Added content is placed on the current page · signatures are visual marks, not digital signatures").font(.caption2).foregroundStyle(.secondary)
        }.padding(10).background(.bar).disabled(session.document==nil || session.interactionBlocked)
    }
}
struct PlacementEditor:View {
    @ObservedObject var session:DocumentSession
    let draft:PlacementDraft
    @State private var content:PlacementContent
    @State private var width:Double
    @State private var height:Double
    @State private var color:Color
    @State private var opacity:Double
    @State private var imageURL:URL?
    @State private var signatureMode="Draw"
    @State private var error:String?
    init(session:DocumentSession,draft:PlacementDraft){
        self.session=session;self.draft=draft
        var value=draft.original?.placement ?? PlacementContent()
        if draft.kind == .addedText,value.text==nil{value.text="";value.lockAspect=false}
        _content=State(initialValue:value);_width=State(initialValue:draft.original?.width ?? min(320,draft.crop.width-16));_height=State(initialValue:draft.original?.height ?? min(120,draft.crop.height-16))
        _color=State(initialValue:Color(nsColor:(draft.original?.style.stroke ?? DrawingColor(r:0.05,g:0.05,b:0.05)).color()));_opacity=State(initialValue:draft.original?.style.opacity ?? 1)
        _signatureMode=State(initialValue:value.png==nil ? "Draw":"Import Image")
    }
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            Text((draft.original==nil ? "Add ":"Edit ")+draft.kind.title).font(.title2.bold())
            Text("Current page · visible size \(Int(draft.crop.width)) × \(Int(draft.crop.height)) pt · original PDF stays unchanged").font(.caption).foregroundStyle(.secondary)
            if draft.kind == .addedText{
                TextEditor(text:Binding(get:{content.text ?? ""},set:{content.text=$0})).font(.body).frame(height:130).border(.secondary.opacity(0.3)).accessibilityLabel("Added text contents")
                Text("\((content.text ?? "").utf8.count) / 8,192 bytes · Font size: 8–144 pt").font(.caption).foregroundStyle((content.text?.utf8.count ?? 0)>8192 ? .red:.secondary)
                HStack{
                    Picker("Font",selection:$content.font){ForEach(Array(Set(PlacementAppearance.fonts+[content.font])).sorted(),id:\.self){Text($0).tag($0)}}.frame(width:240).help("Installed local font; native fallback handles Devanagari")
                    TextField("Size",value:$content.fontSize,format:.number).frame(width:65).textFieldStyle(.roundedBorder).accessibilityLabel("Text font size");Text("pt")
                    Picker("Alignment",selection:$content.alignment){ForEach(PlacementContent.TextAlignment.allCases,id:\.self){Text($0.rawValue.capitalized).tag($0)}}.frame(width:150)
                }
                Text("Adds a new wrapped text box; it does not replace existing PDF text. Text must fit completely before it can be added.").font(.caption).foregroundStyle(.secondary)
            }else{
                if draft.kind == .visualSignature{
                    Text("Visual mark only — no certificate, identity verification or cryptographic digital signature.").font(.caption).foregroundStyle(.secondary)
                    Picker("Signature source",selection:$signatureMode){Text("Draw").tag("Draw");Text("Import Image").tag("Import Image")}.pickerStyle(.segmented)
                }
                if draft.kind == .visualSignature && signatureMode=="Draw"{
                    SignaturePad(strokes:$content.strokes).frame(height:180).background(Color.white).border(.secondary.opacity(0.4)).accessibilityLabel("Draw visual signature with mouse or trackpad")
                    HStack{Text("Draw with the mouse or trackpad. Your signature is stored only in this document.").font(.caption).foregroundStyle(.secondary);Spacer();Button("Clear Drawing"){content.strokes=[]}.help("Clear this unsaved signature draft")}
                }else{
                    HStack{Button("Choose Local Image…"){chooseImage()}.help("Choose a single-frame JPG, PNG, TIFF or HEIC on this Mac");Text(imageURL?.lastPathComponent ?? (content.png==nil ? "No image selected":"Embedded image retained")).font(.caption).lineLimit(1)}
                    Text("Transparency and EXIF orientation are preserved. Images are reduced to at most 2,048 pixels per side; use a transparent PNG for a signature without a paper background.").font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing:10){
                Text("Box width");TextField("Width",value:Binding(get:{width},set:{v in if content.lockAspect,draft.original != nil,width>0{height*=v/width};width=v}),format:.number).frame(width:80).textFieldStyle(.roundedBorder).accessibilityLabel("Placement width")
                Text("Height");TextField("Height",value:Binding(get:{height},set:{v in if content.lockAspect,draft.original != nil,height>0{width*=v/height};height=v}),format:.number).frame(width:80).textFieldStyle(.roundedBorder).accessibilityLabel("Placement height").disabled(draft.original==nil && content.lockAspect && (draft.kind == .image || (draft.kind == .visualSignature && signatureMode=="Import Image"))).help("New locked images use their natural aspect ratio; unlock to choose an independent height");Text("pt")
                if draft.kind != .addedText{Toggle("Lock aspect ratio",isOn:$content.lockAspect).toggleStyle(.checkbox).help("Preserve proportions when resizing; new images use their natural aspect ratio")}
            }
            HStack{
                if draft.kind == .addedText || (draft.kind == .visualSignature && signatureMode=="Draw"){ColorPicker("Color",selection:$color,supportsOpacity:false).fixedSize().help("Color of added text or drawn visual signature")}
                Picker("Opacity",selection:$opacity){ForEach([0.1,0.25,0.5,0.75,1],id:\.self){v in Text("\(Int(v*100))%").tag(v)}}.frame(width:150).help("Opacity of this placement")
                Spacer()
            }
            if let error{Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)}
            if session.busy{HStack{ProgressView().controlSize(.small);Text("Preparing locally…").font(.caption);Spacer();Button("Cancel Processing"){session.cancel()}}}
            HStack{
                Button("Cancel"){if session.busy{session.cancel()}else{session.placementEditor=nil}}.keyboardShortcut(.cancelAction)
                Spacer()
                Button(draft.original==nil ? "Add to Current Page":"Apply Changes"){submit()}.keyboardShortcut(.defaultAction).disabled(!ready || session.busy)
            }
        }.padding(20).frame(width:650).interactiveDismissDisabled()
    }
    private var ready:Bool{
        if draft.kind == .addedText{return !(content.text ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && (content.text?.utf8.count ?? 0)<=8192}
        if draft.kind == .visualSignature && signatureMode=="Draw"{return !content.strokes.isEmpty}
        return imageURL != nil || content.png != nil
    }
    private func chooseImage(){
        guard !session.busy else{return};let panel=NSOpenPanel();panel.allowedContentTypes=[.jpeg,.png,.tiff,.heic];panel.allowsMultipleSelection=false;panel.message="Place one local image; transparent pixels stay transparent."
        guard let window=NSApp.keyWindow else{return}
        panel.beginSheetModal(for:window){response in if response == .OK{imageURL=panel.url}}
    }
    private func submit(){
        error=nil;var value=content
        if draft.kind == .visualSignature && signatureMode=="Draw"{value.png=nil;value.text=nil}
        if draft.kind == .image || (draft.kind == .visualSignature && signatureMode=="Import Image"){value.strokes=[];value.text=nil}
        let request=PlacementRequest(draftID:draft.id,content:value,color:DrawingColor(NSColor(color)),opacity:opacity,width:width,height:height,imageURL:signatureMode=="Draw" && draft.kind == .visualSignature ? nil:imageURL)
        Task{do{try await session.preparePlacement(request)}catch is CancellationError{error="Cancelled. No placement was added or changed."}catch{self.error=error.localizedDescription}}
    }
}

struct SignaturePad:NSViewRepresentable {
    @Binding var strokes:[[DrawingPoint]]
    func makeNSView(context:Context)->SignaturePadView{let view=SignaturePadView();view.changed={strokes=$0};return view}
    func updateNSView(_ view:SignaturePadView,context:Context){view.changed={strokes=$0};view.strokes=strokes;view.needsDisplay=true}
}
final class SignaturePadView:NSView {
    var strokes:[[DrawingPoint]]=[]
    var changed:(([[DrawingPoint]])->Void)?
    private var pending:[DrawingPoint]=[]
    override var isFlipped:Bool{true}
    private func point(_ event:NSEvent)->DrawingPoint{let p=convert(event.locationInWindow,from:nil);return DrawingPoint(x:min(1,max(0,p.x/max(1,bounds.width))),y:min(1,max(0,1-p.y/max(1,bounds.height))))}
    override func mouseDown(with event:NSEvent){guard strokes.count<64,strokes.reduce(0,{$0+$1.count})<4094 else{return};pending=[point(event)];needsDisplay=true}
    override func mouseDragged(with event:NSEvent){guard !pending.isEmpty,pending.count+strokes.reduce(0,{$0+$1.count})<4096 else{return};pending.append(point(event));needsDisplay=true}
    override func mouseUp(with event:NSEvent){if !pending.isEmpty,pending.count+strokes.reduce(0,{$0+$1.count})<4096{pending.append(point(event))};if pending.count>=2{strokes.append(pending);changed?(strokes)};pending=[];needsDisplay=true}
    override func draw(_ dirtyRect:NSRect){NSColor.white.setFill();bounds.fill();NSColor.black.setStroke();for stroke in strokes+(pending.isEmpty ? []:[pending]){let path=NSBezierPath();path.lineWidth=2;path.lineCapStyle = .round;path.lineJoinStyle = .round;for (i,p) in stroke.enumerated(){let q=CGPoint(x:p.x*bounds.width,y:(1-p.y)*bounds.height);if i==0{path.move(to:q)}else{path.line(to:q)}};path.stroke()}}
}
