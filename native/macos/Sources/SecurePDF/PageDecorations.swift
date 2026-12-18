import SwiftUI
import PDFKit
import CoreText
import UniformTypeIdentifiers

struct PlacementTransform:Codable,Hashable,Sendable{
    var width:Double;var height:Double;var angle:Double
    var valid:Bool{[width,height,angle].allSatisfy(\.isFinite) && (8...14400).contains(width) && (8...14400).contains(height) && abs(angle)<=720}
}
enum DecorationKind:String,Codable,Sendable{case watermark,headerFooter
    var title:String{self == .watermark ? "Watermark":"Header, Footer & Page Numbers"}
}
enum DecorationAnchor:String,Codable,CaseIterable,Sendable{
    case topLeft="Top Left",top="Top",topRight="Top Right",left="Left",center="Center",right="Right",bottomLeft="Bottom Left",bottom="Bottom",bottomRight="Bottom Right"
    var horizontal:Int{switch self{case .topLeft,.left,.bottomLeft:return 0;case .topRight,.right,.bottomRight:return 2;default:return 1}}
    var vertical:Int{switch self{case .topLeft,.top,.topRight:return 0;case .bottomLeft,.bottom,.bottomRight:return 2;default:return 1}}
}
struct DecorationRecipe:Codable,Hashable,Sendable{
    var kind=DecorationKind.watermark
    var text="DRAFT · प्रारूप"
    var font="Helvetica"
    var fontSize=32.0
    var color=DrawingColor(r:0.35,g:0.35,b:0.35)
    var opacity=0.25
    var angle = -35.0
    var widthPercent=60.0
    var inset=24.0
    var anchor=DecorationAnchor.center
    var headerLeft:String? = nil
    var headerCenter:String? = nil
    var headerRight:String? = nil
    var footerLeft:String? = nil
    var footerCenter:String? = nil
    var footerRight:String? = nil
    var numberStart:Int? = nil
    var numberStyle:DecorationNumberStyle? = nil
    static func initial(_ kind:DecorationKind)->Self{
        var r=Self();r.kind=kind
        if kind == .headerFooter{r.fontSize=12;r.opacity=1;r.angle=0;r.footerCenter="{page} / {pages}"}
        return r
    }
    var fields:[String]{[headerLeft,headerCenter,headerRight,footerLeft,footerCenter,footerRight].map{$0 ?? ""}}
    var valid:Bool{
        fields.allSatisfy{$0.utf8.count<=512 && !$0.contains("\0")} && (1...999999).contains(numberStart ?? 1) && text.utf8.count<=2048 && !text.contains("\0") && font.utf8.count<=160 && color.valid && [fontSize,opacity,angle,widthPercent,inset].allSatisfy(\.isFinite) && (8...144).contains(fontSize) && (0.05...1).contains(opacity) && (-180...180).contains(angle) && (5...95).contains(widthPercent) && (0...1000).contains(inset)
    }
}
enum DecorationNumberStyle:String,Codable,CaseIterable,Sendable{case decimal="1, 2, 3",hindi="१, २, ३",roman="i, ii, iii"
    func string(_ n:Int)throws->String{
        guard n>0,n<=1000999 else{throw PageDecoration.error("Page numbers must stay positive and below 1,001,000.")}
        if self == .decimal{return String(n)}
        if self == .hindi{return String(String(n).map{Character(UnicodeScalar(0x0966+Int(String($0))!)!)})}
        guard n<=3999 else{throw PageDecoration.error("Roman numbering supports 1–3999. Choose decimal/Hindi or a lower start number.")}
        var remainder=n,result=""
        for (v,t) in [(1000,"m"),(900,"cm"),(500,"d"),(400,"cd"),(100,"c"),(90,"xc"),(50,"l"),(40,"xl"),(10,"x"),(9,"ix"),(5,"v"),(4,"iv"),(1,"i")]{while remainder>=v{result+=t;remainder-=v}}
        return result
    }
}
enum DecorationScope:String,CaseIterable{case current="Current",selected="Selected",all="All",range="Page range"}
struct DecorationDraft:Identifiable,Sendable{
    let id=UUID();let documentID:UUID;let revision:UInt64;let current:UUID;let selected:Set<UUID>;let kind:DecorationKind;let request:ExportRequest
    func targets(_ scope:DecorationScope,range:String)throws->Set<UUID>{
        switch scope{case .current:return [current];case .selected:guard !selected.isEmpty else{throw DocumentError.preservation("Select pages first, or choose Current, All or Page range.")};return selected
        case .all:return Set(request.pages.map(\.id))
        case .range:return Set(try PageRanges.parse(range,count:request.pages.count).map{request.pages[$0-1].id})}
    }
}
struct DecorationInput:Sendable{var recipe:DecorationRecipe;var png:Data?;var imageURL:URL?;var remove=false}
struct PreparedDecoration:Sendable{let pages:[PageState];let original:ProtectedSource?;let importedBytes:Int}
enum PageDecoration{
    static func error(_ message:String)->DocumentError{.preservation(message+" No pages were changed.")}
    static func center(_ u:Double,_ v:Double,box:CGRect,rotation:Int)->CGPoint{
        switch rotation{case 90:return CGPoint(x:box.minX+v*box.width,y:box.minY+u*box.height)
        case 180:return CGPoint(x:box.maxX-u*box.width,y:box.minY+v*box.height)
        case 270:return CGPoint(x:box.maxX-v*box.width,y:box.maxY-u*box.height)
        default:return CGPoint(x:box.minX+u*box.width,y:box.maxY-v*box.height)}
    }
    static func model(_ recipe:DecorationRecipe,png:Data?,box:CGRect,rotation:Int)throws->DrawingAnnotation{
        guard recipe.valid,PageRectangle(box).valid,rotation%90==0 else{throw error("Choose valid text, size, opacity and page geometry.")}
        let turned=rotation%180 != 0,dw=turned ? box.height:box.width,dh=turned ? box.width:box.height
        let width=dw*recipe.widthPercent/100
        var content=PlacementContent(text:png==nil ? recipe.text:nil,font:recipe.font,fontSize:recipe.fontSize,alignment:.center,png:png)
        let height:Double
        if let png{let image=try PlacementAppearance.image(png);height=width*Double(image.height)/Double(image.width)}else{
            guard !recipe.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{throw error("Enter watermark text or choose a local image.")}
            let text=NSAttributedString(string:recipe.text,attributes:[.font:try PlacementAppearance.font(content)])
            let setter=CTFramesetterCreateWithAttributedString(text)
            height=ceil(CTFramesetterSuggestFrameSizeWithConstraints(setter,CFRange(location:0,length:text.length),nil,CGSize(width:max(1,width-4),height:14400),nil).height)+8
        }
        let angle=recipe.angle * .pi/180
        let bw=abs(width*cos(angle))+abs(height*sin(angle)),bh=abs(width*sin(angle))+abs(height*cos(angle))
        let margin=recipe.inset
        guard bw+2*margin<=dw,bh+2*margin<=dh else{throw error("The watermark does not fit this page. Reduce width, font size, angle or inset.")}
        func location(_ anchor:Int,_ extent:Double,_ page:Double)->Double{anchor==0 ? margin+extent/2:anchor==2 ? page-margin-extent/2:page/2}
        let point=center(location(recipe.anchor.horizontal,bw,dw)/dw,location(recipe.anchor.vertical,bh,dh)/dh,box:box,rotation:rotation)
        let pdfAngle=recipe.angle+Double(rotation),r=pdfAngle * .pi/180
        let pw=abs(width*cos(r))+abs(height*sin(r)),ph=abs(width*sin(r))+abs(height*cos(r))
        content.transform=PlacementTransform(width:width,height:height,angle:pdfAngle);content.decoration=recipe
        var model=DrawingAnnotation(kind:png==nil ? .addedText:.image,x:point.x-pw/2,y:point.y-ph/2,width:pw,height:ph)
        model.placement=content;model.style.stroke=recipe.color;model.style.opacity=recipe.opacity;model=model.canonicalized()
        guard model.valid,box.insetBy(dx:-0.001,dy:-0.001).contains(model.rect) else{throw error("The watermark extends beyond the visible page.")}
        _=try PlacementAppearance.data(model);return model
    }
    static func expanded(_ template:String,index:Int,count:Int,label:String,recipe:DecorationRecipe)throws->String{
        var test=template
        for key in ["{page}","{pages}","{label}"]{test=test.replacingOccurrences(of:key,with:"")}
        guard !test.contains("{"),!test.contains("}") else{throw error("Use only {page}, {pages} and {label} placeholders.")}
        let style=recipe.numberStyle ?? .decimal
        var result=template
        if result.contains("{page}"){result=result.replacingOccurrences(of:"{page}",with:try style.string((recipe.numberStart ?? 1)+index))}
        if result.contains("{pages}"){result=result.replacingOccurrences(of:"{pages}",with:try style.string(count))}
        return result.replacingOccurrences(of:"{label}",with:label)
    }
    static func headers(_ recipe:DecorationRecipe,box:CGRect,rotation:Int,index:Int,count:Int,label:String)throws->[DrawingAnnotation]{
        guard recipe.valid else{throw error("Choose valid header/footer settings.")}
        let dw=rotation%180==0 ? box.width:box.height,dh=rotation%180==0 ? box.height:box.width
        let width=(dw-2*recipe.inset-16)/3
        guard width>=12 else{throw error("The header/footer inset is too large for this page.")}
        var result:[DrawingAnnotation]=[]
        for (slot,template) in recipe.fields.enumerated() where !template.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty{
            let text=try expanded(template,index:index,count:count,label:label,recipe:recipe)
            guard text.utf8.count<=2048 else{throw error("The expanded header/footer is too long. Shorten the text or PDF label.")}
            let alignment:PlacementContent.TextAlignment=slot%3==0 ? .left:slot%3==1 ? .center:.right
            var content=PlacementContent(text:text,font:recipe.font,fontSize:recipe.fontSize,alignment:alignment)
            let attributed=NSAttributedString(string:text,attributes:[.font:try PlacementAppearance.font(content)])
            let setter=CTFramesetterCreateWithAttributedString(attributed)
            let height=max(8,ceil(CTFramesetterSuggestFrameSizeWithConstraints(setter,CFRange(location:0,length:attributed.length),nil,CGSize(width:width-4,height:14400),nil).height)+8)
            guard height+recipe.inset<=dh/4 else{throw error("Header/footer text takes more than a quarter page. Reduce font size, inset or text.")}
            let x=recipe.inset+Double(slot%3)*(width+8)+width/2,y=slot<3 ? recipe.inset+height/2:dh-recipe.inset-height/2
            let point=center(x/dw,y/dh,box:box,rotation:rotation)
            content.transform=PlacementTransform(width:width,height:height,angle:Double(rotation));content.decoration=recipe
            let turned=rotation%180 != 0
            var model=DrawingAnnotation(kind:.addedText,x:point.x-(turned ? height:width)/2,y:point.y-(turned ? width:height)/2,width:turned ? height:width,height:turned ? width:height)
            model.placement=content;model.style.stroke=recipe.color;model.style.opacity=recipe.opacity;model=model.canonicalized()
            guard model.valid,box.insetBy(dx:-0.001,dy:-0.001).contains(model.rect) else{throw error("The header/footer falls outside the visible page.")}
            _=try PlacementAppearance.data(model);result.append(model)
        }
        guard !result.isEmpty else{throw error("Enter at least one header or footer, or choose Remove.")}
        return result
    }
    static func prepare(_ draft:DecorationDraft,ids:Set<UUID>,input:DecorationInput,cancellation:WorkCancellation,progress:@Sendable(Double)->Void)throws->PreparedDecoration{
        guard !ids.isEmpty,ids.isSubset(of:Set(draft.request.pages.map(\.id))),input.recipe.kind==draft.kind,(input.remove || input.recipe.valid) else{throw error("Choose valid pages and settings.")}
        var png=input.png,original:ProtectedSource?,importedBytes=0
        if !input.remove,let url=input.imageURL{let prepared=try PlacementAppearance.importedImage(url,cancellation:cancellation);png=prepared.0;original=prepared.2;importedBytes=png?.count ?? 0}
        let sources=try ExportSources(draft.request,cancellation:cancellation);var pages=draft.request.pages,done=0
        if let catalog=sources.base.documentRef?.catalog{var form:CGPDFObjectRef?;if CGPDFDictionaryGetObject(catalog,"AcroForm",&form){throw error("Watermark/header/footer editing is unavailable for interactive forms or signature fields until their catalog preservation is verified. Keep the original; use a separate non-form copy.")}}
        for i in pages.indices where ids.contains(pages[i].id){
            try cancellation.check()
            try autoreleasepool{
                pages[i].drawings.removeAll{$0.placement?.decoration?.kind==draft.kind}
                if !input.remove{
                    let source=try sources.page(pages[i],cancellation:cancellation),box=pages[i].crop?.rect ?? source.bounds(for:.cropBox)
                    if draft.kind == .watermark{pages[i].drawings.append(try model(input.recipe,png:png,box:box,rotation:pages[i].rotation))}
                    else{pages[i].drawings += try headers(input.recipe,box:box,rotation:pages[i].rotation,index:i,count:pages.count,label:source.label ?? String(i+1))}
                }
            }
            let bytes=pages.reduce(0){$0+$1.drawings.reduce(0){$0+($1.placement?.png?.count ?? 0)}},pixels=pages.reduce(0){$0+$1.drawings.reduce(0){$0+($1.placement?.decodedPixels ?? 0)}}
            guard bytes<=16*1024*1024,pixels<=16*1024*1024 else{throw error("Image watermark exceeds the document's 16 MiB / 16 megapixel placement budget. Use a smaller image or fewer pages.")}
            done+=1;progress(Double(done)/Double(ids.count))
        }
        try cancellation.check();return PreparedDecoration(pages:pages,original:original,importedBytes:importedBytes)
    }
    static func preview(_ draft:DecorationDraft,input:DecorationInput,cancellation:WorkCancellation)throws->ThumbnailImage{
        let prepared=try prepare(draft,ids:[draft.current],input:input,cancellation:cancellation,progress:{_ in})
        let request=ExportRequest(source:draft.request.source,snapshot:draft.request.snapshot,pages:prepared.pages,modified:true,sources:draft.request.sources,protectedInputs:draft.request.protectedInputs,engineResources:draft.request.engineResources)
        return try CropOperation.preview(CropDraft(documentID:draft.documentID,revision:draft.revision,current:draft.current,selected:[],request:request),cancellation:cancellation)
    }
}
@MainActor extension DocumentSession{
    func beginDecoration(_ kind:DecorationKind){
        guard !interactionBlocked,let documentID,let currentPageID else{return}
        do{decorationEditor=DecorationDraft(documentID:documentID,revision:revision,current:currentPageID,selected:selectedPageIDs,kind:kind,request:try workingExportRequest())}catch{presentOperationError(error)}
    }
}
struct DecorationSheet:View{
    @ObservedObject var session:DocumentSession
    let draft:DecorationDraft
    @State private var recipe:DecorationRecipe
    @State private var png:Data?
    @State private var imageURL:URL?
    @State private var mode="Text"
    @State private var scope=DecorationScope.all
    @State private var range=""
    @State private var preview:ThumbnailImage?
    @State private var previewing=false
    @State private var previewTask:Task<Void,Never>?
    @State private var previewToken=WorkCancellation()
    @State private var error:String?
    init(session:DocumentSession,draft:DecorationDraft){
        self.session=session;self.draft=draft
        let existing=draft.request.pages.first{$0.id==draft.current}?.drawings.first{$0.placement?.decoration?.kind==draft.kind}?.placement
        _recipe=State(initialValue:existing?.decoration ?? DecorationRecipe.initial(draft.kind));_png=State(initialValue:existing?.png);_mode=State(initialValue:existing?.png==nil ? "Text":"Image")
    }
    var input:DecorationInput{DecorationInput(recipe:recipe,png:mode=="Image" ? png:nil,imageURL:mode=="Image" ? imageURL:nil)}
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            Text(draft.kind.title).font(.title2.bold())
            Text(draft.kind == .watermark ? "Add or replace SecurePDF watermarks on chosen pages. Source content is retained; watermarks are editable overlays, not security or redaction.":"Add or replace SecurePDF headers, footers and numbers. These overlay existing content; review every page for overlap. Numbers are fixed until you apply again after reorder/insert.").font(.caption).foregroundStyle(.secondary)
            HStack(alignment:.top,spacing:20){
                VStack(alignment:.leading,spacing:10){
                    if draft.kind == .headerFooter{
                        headerFields
                    }else{
                    // Avoid macOS segmented-control update churn while the job disables
                    // this sheet. A native menu preserves explicit content mode.
                    Picker("Content",selection:$mode){Text("Text").tag("Text");Text("Image").tag("Image")}.pickerStyle(.menu)
                    if mode=="Text"{
                        TextField("Watermark text",text:$recipe.text).textFieldStyle(.roundedBorder).accessibilityLabel("Watermark text")
                        Picker("Font",selection:$recipe.font){ForEach(Array(Set(PlacementAppearance.fonts+[recipe.font])).sorted(),id:\.self){Text($0).tag($0)}}
                        HStack{Text("Size (pt)");TextField("Font size",value:$recipe.fontSize,format:.number).textFieldStyle(.roundedBorder).accessibilityLabel("Watermark font size")}
                        ColorPicker("Text color",selection:Binding(get:{Color(nsColor:recipe.color.color())},set:{recipe.color=DrawingColor(NSColor($0))}),supportsOpacity:false)
                    }else{
                        Button("Choose Local Image…"){chooseImage()}.help("Import one local JPG, PNG, TIFF or HEIC; transparent pixels are retained")
                        Text(imageURL?.lastPathComponent ?? (png==nil ? "No image chosen":"Saved embedded image")).font(.caption).lineLimit(1)
                    }
                    }
                    if draft.kind == .watermark{
                    Picker("Position",selection:$recipe.anchor){ForEach(DecorationAnchor.allCases,id:\.self){Text($0.rawValue).tag($0)}}
                    numeric("Width (%)",value:$recipe.widthPercent);numeric("Angle (° counterclockwise)",value:$recipe.angle)
                    }
                    numeric("Inset (pt)",value:$recipe.inset)
                    HStack{Text("Opacity");Slider(value:$recipe.opacity,in:0.05...1);Text("\(Int(recipe.opacity*100))%").monospacedDigit()}.help("Overlay transparency; underlying PDF content remains intact")
                }.frame(width:330)
                VStack{
                    if let preview{Image(decorative:preview.image,scale:1).resizable().scaledToFit().frame(width:260,height:290)}else{Text("Preview current page before applying").foregroundStyle(.secondary).frame(width:260,height:290)}
                    Button(previewing ? "Preparing preview…":"Update Preview"){updatePreview()}.disabled(previewing || session.busy).help("Render these settings locally on the current page; no document changes")
                    Text("Preview: current page · placement follows each page’s visible crop and rotation").font(.caption).foregroundStyle(.secondary)
                }.frame(width:260)
            }.disabled(session.busy)
            HStack{Picker("Pages",selection:$scope){ForEach(DecorationScope.allCases,id:\.self){Text($0.rawValue).tag($0)}}.frame(width:230);if scope == .range{TextField("1-3,5,8-10",text:$range).textFieldStyle(.roundedBorder)};Text(scopeSummary).font(.caption).foregroundStyle(.secondary)}.disabled(session.busy)
            if let error{Text(error).foregroundStyle(.red).font(.caption).textSelection(.enabled)}
            if session.busy{HStack{ProgressView(value:session.progress);Button("Cancel Processing"){session.cancel()}}}
            HStack{
                Button("Cancel"){if session.busy{session.cancel()}else{stopPreview();session.decorationEditor=nil}}.keyboardShortcut(.cancelAction)
                Button(draft.kind == .watermark ? "Remove Watermarks":"Remove Headers/Footers",role:.destructive){submit(remove:true)}.disabled(session.busy || previewing).help("Remove only this SecurePDF decoration type in the chosen scope; other annotations stay intact and Undo restores removed items")
                Spacer();Button(draft.kind == .watermark ? "Apply Watermark":"Apply Headers/Footers"){submit(remove:false)}.keyboardShortcut(.defaultAction).disabled(session.busy || previewing || !recipe.valid || (draft.kind == .watermark && mode=="Image" && png==nil && imageURL==nil))
            }
        }.padding(20).frame(width:700).interactiveDismissDisabled()
        .onChange(of:recipe){_ in preview=nil}.onChange(of:mode){_ in preview=nil}.onDisappear{stopPreview()}
    }
    private var headerFields:some View{
        VStack(alignment:.leading,spacing:8){
            Text("Header").font(.headline)
            field("Header left",\.headerLeft);field("Header center",\.headerCenter);field("Header right",\.headerRight)
            Text("Footer").font(.headline)
            field("Footer left",\.footerLeft);field("Footer center",\.footerCenter);field("Footer right",\.footerRight)
            Text("{page} = current position + start − 1 · {pages} = document count · {label} = source PDF label").font(.caption2).foregroundStyle(.secondary)
            HStack{
                Button("Page N of M"){recipe.footerCenter="Page {page} of {pages}"}.help("Set the center footer to a page/count template")
                TextField("Start",value:Binding(get:{recipe.numberStart ?? 1},set:{recipe.numberStart=$0}),format:.number).frame(width:70).textFieldStyle(.roundedBorder).accessibilityLabel("Number on document page 1")
            }
            Picker("Numbers",selection:Binding(get:{recipe.numberStyle ?? .decimal},set:{recipe.numberStyle=$0})){ForEach(DecorationNumberStyle.allCases,id:\.self){Text($0.rawValue).tag($0)}}
            Picker("Font",selection:$recipe.font){ForEach(Array(Set(PlacementAppearance.fonts+[recipe.font])).sorted(),id:\.self){Text($0).tag($0)}}
            numeric("Size (pt)",value:$recipe.fontSize)
            ColorPicker("Text color",selection:Binding(get:{Color(nsColor:recipe.color.color())},set:{recipe.color=DrawingColor(NSColor($0))}),supportsOpacity:false)
        }
    }
    private func field(_ label:String,_ key:WritableKeyPath<DecorationRecipe,String?>)->some View{
        TextField(label,text:Binding(get:{recipe[keyPath:key] ?? ""},set:{recipe[keyPath:key]=$0})).textFieldStyle(.roundedBorder).accessibilityLabel(label)
    }
    private var scopeSummary:String{do{return "\(try draft.targets(scope,range:range).count) pages"}catch{return error.localizedDescription}}
    private func numeric(_ label:String,value:Binding<Double>)->some View{HStack{Text(label);Spacer();TextField(label,value:value,format:.number).frame(width:90).textFieldStyle(.roundedBorder).accessibilityLabel(label)}}
    private func stopPreview(){previewToken.cancel();previewTask?.cancel()}
    private func updatePreview(){
        stopPreview();let token=WorkCancellation();previewToken=token;previewing=true;error=nil;let request=input
        previewTask=Task{defer{previewing=false};do{let image=try await withTaskCancellationHandler(operation:{try await Task.detached{try PageDecoration.preview(draft,input:request,cancellation:token)}.value},onCancel:{token.cancel()});try token.check();preview=image}catch is CancellationError{}catch{self.error=error.localizedDescription}}
    }
    private func chooseImage(){let panel=NSOpenPanel();panel.allowedContentTypes=[.jpeg,.png,.tiff,.heic];panel.allowsMultipleSelection=false;panel.message="Choose a local watermark image. Nothing is uploaded.";guard let window=NSApp.keyWindow else{return};panel.beginSheetModal(for:window){response in if response == .OK{imageURL=panel.url;png=nil;preview=nil}}}
    private func submit(remove:Bool){error=nil;do{let ids=try draft.targets(scope,range:range);var request=input;request.remove=remove;Task{do{try await session.applyDecoration(draft,ids:ids,input:request)}catch is CancellationError{error="Cancelled. No pages were changed."}catch{self.error=error.localizedDescription}}}catch{self.error=error.localizedDescription}}
}
