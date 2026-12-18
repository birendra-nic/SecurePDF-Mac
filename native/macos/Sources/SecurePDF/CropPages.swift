import SwiftUI
import PDFKit

struct PageRectangle:Codable,Hashable,Sendable{
    var x:Double;var y:Double;var width:Double;var height:Double
    init(_ r:CGRect){x=r.minX;y=r.minY;width=r.width;height=r.height}
    var rect:CGRect{CGRect(x:x,y:y,width:width,height:height)}
    var valid:Bool{[x,y,width,height].allSatisfy{$0.isFinite && abs($0)<=1_000_000} && width>0 && height>0}
}
struct CropRegion:Equatable,Sendable{
    // Display-space, normalized from the visible top-left, independent of zoom.
    var x=0.05,y=0.05,width=0.9,height=0.9
    static let full=Self(x:0,y:0,width:1,height:1)
    var valid:Bool{[x,y,width,height].allSatisfy(\.isFinite) && x>=0 && y>=0 && width>0 && height>0 && x+width<=1.00000001 && y+height<=1.00000001}
    func pdfRect(in box:CGRect,rotation:Int)throws->CGRect{
        guard valid else{throw DocumentError.preservation("Choose a nonempty crop rectangle inside the preview. No pages were changed.")}
        func point(_ u:Double,_ v:Double)->CGPoint{
            switch ((rotation%360)+360)%360{
            case 90:return CGPoint(x:box.minX+v*box.width,y:box.minY+u*box.height)
            case 180:return CGPoint(x:box.maxX-u*box.width,y:box.minY+v*box.height)
            case 270:return CGPoint(x:box.maxX-v*box.width,y:box.maxY-u*box.height)
            default:return CGPoint(x:box.minX+u*box.width,y:box.maxY-v*box.height)
            }
        }
        let a=point(x,y),b=point(x+width,y+height)
        // Inward projection matches PDFKit's four-decimal box serialization.
        let left=ceil(min(a.x,b.x)*10000)/10000,right=floor(max(a.x,b.x)*10000)/10000
        let bottom=ceil(min(a.y,b.y)*10000)/10000,top=floor(max(a.y,b.y)*10000)/10000
        let rect=CGRect(x:left,y:bottom,width:right-left,height:top-bottom)
        guard rect.width>=8,rect.height>=8 else{throw DocumentError.preservation("Each cropped page must remain at least 8 × 8 PDF points. Increase the rectangle; no pages were changed.")};return rect
    }
}
enum CropScope:String,CaseIterable{case current="Current page",selected="Selected pages",all="All pages"}
struct CropDraft:Identifiable,Sendable{
    let id=UUID();let documentID:UUID;let revision:UInt64;let current:UUID;let selected:Set<UUID>;let request:ExportRequest
    func targets(_ scope:CropScope)->Set<UUID>{scope == .current ? [current]:scope == .selected ? selected:Set(request.pages.map(\.id))}
}
enum CropOperation{
    // PDFKit extracts against the immutable CGPDFPage CropBox, not a later
    // setBounds expansion. Materialize a verified private full-media canvas
    // only when Reset needs to reveal text outside that underlying box.
    static func expandedCanvas(_ request:ExportRequest,cancellation:WorkCancellation,progress:@escaping @Sendable(Double)->Void)throws->PreparedCropCanvas{
        let root=try SecureFileAccess.workspace()
        do{
            let sources=try ExportSources(request,cancellation:cancellation)
            var states=request.pages
            for i in states.indices{try cancellation.check();let p=try sources.page(states[i]);states[i].crop=PageRectangle(p.bounds(for:.mediaBox))}
            var unprotected=request.source;unprotected.encryptedSnapshot=nil
            let full=ExportRequest(source:unprotected,snapshot:request.snapshot,pages:states,modified:true,sources:request.sources,protectedInputs:request.protectedInputs,engineResources:request.engineResources)
            let path=root.appendingPathComponent("canvas.pdf")
            try ExportCoordinator.export(full,to:path,cancellation:cancellation,progress:progress,privateWorkingCopy:true)
            guard let doc=PDFDocument(url:path),doc.pageCount==states.count else{throw DocumentError.invalidPDF}
            return PreparedCropCanvas(root:root,document:doc)
        }catch{try? FileManager.default.removeItem(at:root);throw error}
    }
    static func preview(_ draft:CropDraft,cancellation:WorkCancellation)throws->ThumbnailImage{
        let input=try ExportSources(draft.request,cancellation:cancellation),state=try draft.request.pages.first{$0.id==draft.current}.unwrapCrop()
        let page=try input.page(state,cancellation:cancellation);if let crop=state.crop{page.setBounds(crop.rect,for:.cropBox)};page.rotation=state.rotation
        try DrawingCodec.apply(state.drawings,to:page)
        let image=try NotePresentation.preview(page,models:state.drawings,size:CGSize(width:1000,height:1000));try cancellation.check();return ThumbnailImage(image)
    }
    static func prepare(_ request:ExportRequest,ids:Set<UUID>,region:CropRegion,reset:Bool,cancellation:WorkCancellation,progress:@Sendable(Double)->Void)throws->[PageState]{
        guard !ids.isEmpty,ids.isSubset(of:Set(request.pages.map(\.id))),reset || region.valid else{throw DocumentError.preservation("Choose pages and a valid crop rectangle. No pages were changed.")}
        let sources=try ExportSources(request,cancellation:cancellation);var next=request.pages,done=0
        // Native serialization can leave widget dictionaries orphaned from the
        // AcroForm catalog even when PDFKit still displays their values. Do not
        // admit a crop whose saved form behavior has not been preserved.
        if let catalog=sources.base.documentRef?.catalog{
            var form:CGPDFObjectRef?
            if CGPDFDictionaryGetObject(catalog,"AcroForm",&form){
                throw DocumentError.preservation("Crop/Reset is unavailable for interactive forms or signature fields: editable form preservation is not verified. No pages were changed. Keep the original; use a separate non-form copy for cropping.")
            }
        }
        for index in next.indices where ids.contains(next[index].id){
            try cancellation.check()
            try autoreleasepool{
                let source=try sources.page(next[index],cancellation:cancellation),media=source.bounds(for:.mediaBox),original=source.bounds(for:.cropBox)
                let effective=next[index].crop?.rect ?? original
                func projected(_ box:CGRect)->CGRect{let a=[box.minX,box.minY,box.maxX,box.maxY].map{($0*10000).rounded()/10000};return CGRect(x:a[0],y:a[1],width:a[2]-a[0],height:a[3]-a[1])}
                let target=reset ? projected(media):region == .full ? effective:try region.pdfRect(in:effective,rotation:next[index].rotation)
                guard PageRectangle(target).valid,media.insetBy(dx:-0.0001,dy:-0.0001).contains(target) else{throw DocumentError.preservation("The crop must stay inside MediaBox. No pages were changed; choose a smaller rectangle.")}
                next[index].originalCrop=PageRectangle(original)
                next[index].crop=(ExportValidation.sameRectangle(target,original) || ExportValidation.nativeDecimalProjection(original,target)) ? nil:PageRectangle(target)
            }
            done+=1;progress(Double(done)/Double(ids.count))
        }
        return next
    }
}
struct PreparedCropCanvas:@unchecked Sendable{let root:URL;let document:PDFDocument}
private extension Optional{
    func unwrapCrop()throws->Wrapped{guard let self else{throw DocumentError.invalidCommand};return self}
}
@MainActor extension DocumentSession{
    func beginCrop(){
        guard !interactionBlocked,let documentID,let currentPageID else{return}
        do{cropEditor=CropDraft(documentID:documentID,revision:revision,current:currentPageID,selected:selectedPageIDs,request:try workingExportRequest())}catch{presentOperationError(error)}
    }
}
struct CropPagesSheet:View{
    @ObservedObject var session:DocumentSession
    let draft:CropDraft
    @State private var region=CropRegion()
    @State private var scope=CropScope.current
    @State private var image:ThumbnailImage?
    @State private var error:String?
    @State private var loading=true
    @State private var previewTask:Task<Void,Never>?
    @State private var token=WorkCancellation()
    var body:some View{
        VStack(alignment:.leading,spacing:12){
            Text("Crop Pages").font(.title2.bold())
            Text("Changes visible bounds only. Hidden content remains in the PDF; this is not redaction.").font(.caption).foregroundStyle(.secondary)
            Picker("Apply to",selection:$scope){ForEach(CropScope.allCases,id:\.self){s in Text(s.rawValue+" (\(draft.targets(s).count))").tag(s).disabled(draft.targets(s).isEmpty)}}.pickerStyle(.segmented).disabled(session.busy)
            if let image{CropPreview(image:image.image,region:$region).frame(height:310).disabled(session.busy)}else if loading{ProgressView("Preparing current-page preview…").frame(maxWidth:.infinity,minHeight:310)}else{Text("Preview unavailable. Cancel and reopen Crop Pages, or reset visible bounds to the full page.").frame(maxWidth:.infinity,minHeight:310)}
            Text("Drag a rectangle in the preview. Selected/all pages use the same proportional inset from each page’s current visible edges, including rotated and mixed-size pages.").font(.caption).foregroundStyle(.secondary)
            HStack{
                percent("Left",get:region.x,set:{region.x=$0})
                percent("Top",get:region.y,set:{region.y=$0})
                percent("Width",get:region.width,set:{region.width=$0})
                percent("Height",get:region.height,set:{region.height=$0})
                Button("Whole Preview"){region = .full}.help("Select the whole current visible page without changing its existing crop")
            }.disabled(session.busy)
            if !region.valid{Text("Enter valid percentages: rectangle must be nonempty and stay inside 0–100%.").font(.caption).foregroundStyle(.red)}
            if let error{Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)}
            if session.busy{HStack{ProgressView(value:session.progress);Button("Cancel Processing"){session.cancel()}}}
            HStack{
                Button("Cancel"){if session.busy{session.cancel()}else{token.cancel();previewTask?.cancel();session.cropEditor=nil}}.keyboardShortcut(.cancelAction)
                Button("Reset to Full Page"){apply(reset:true)}.help("Restore MediaBox as the visible bounds on the chosen pages; Undo restores the prior crop").disabled(loading || session.busy || draft.targets(scope).isEmpty)
                Spacer()
                Button("Apply Crop"){apply(reset:false)}.keyboardShortcut(.defaultAction).disabled(loading || image==nil || session.busy || !region.valid || draft.targets(scope).isEmpty)
            }
        }.padding(20).frame(width:680).interactiveDismissDisabled()
        .onAppear{previewTask=Task{do{let result=try await Task.detached{try CropOperation.preview(draft,cancellation:token)}.value;try token.check();image=result;loading=false}catch is CancellationError{}catch{self.error=error.localizedDescription;loading=false}}}
        .onDisappear{token.cancel();previewTask?.cancel()}
    }
    private func percent(_ title:String,get:Double,set:@escaping(Double)->Void)->some View{
        HStack(spacing:3){Text(title).font(.caption);TextField(title,value:Binding(get:{get*100},set:{set($0/100)}),format:.number.precision(.fractionLength(0...3))).frame(width:55).textFieldStyle(.roundedBorder).accessibilityLabel("Crop \(title.lowercased()) percent");Text("%").font(.caption)}
    }
    private func apply(reset:Bool){error=nil;Task{do{try await session.applyCrop(draft,ids:draft.targets(scope),region:region,reset:reset)}catch is CancellationError{error="Cancelled. No pages were changed."}catch{self.error=error.localizedDescription}}}
}
struct CropPreview:NSViewRepresentable{
    let image:CGImage
    @Binding var region:CropRegion
    func makeNSView(context:Context)->CropPreviewView{let v=CropPreviewView();v.changed={region=$0};return v}
    func updateNSView(_ v:CropPreviewView,context:Context){v.image=image;v.region=region;v.changed={region=$0};v.needsDisplay=true}
}
final class CropPreviewView:NSView{
    var image:CGImage?;var region=CropRegion();var changed:((CropRegion)->Void)?;private var start:CGPoint?
    override var isFlipped:Bool{true}
    var imageRect:CGRect{guard let image else{return .zero};let scale=min(bounds.width/Double(image.width),bounds.height/Double(image.height));let size=CGSize(width:Double(image.width)*scale,height:Double(image.height)*scale);return CGRect(x:(bounds.width-size.width)/2,y:(bounds.height-size.height)/2,width:size.width,height:size.height)}
    private func point(_ e:NSEvent)->CGPoint{let r=imageRect,p=convert(e.locationInWindow,from:nil);return CGPoint(x:min(1,max(0,(p.x-r.minX)/max(1,r.width))),y:min(1,max(0,(p.y-r.minY)/max(1,r.height))))}
    override func mouseDown(with e:NSEvent){guard imageRect.contains(convert(e.locationInWindow,from:nil)) else{return};start=point(e)}
    override func mouseDragged(with e:NSEvent){guard let a=start else{return};let p=point(e);region=CropRegion(x:min(a.x,p.x),y:min(a.y,p.y),width:abs(p.x-a.x),height:abs(p.y-a.y));changed?(region);needsDisplay=true}
    override func mouseUp(with e:NSEvent){mouseDragged(with:e);start=nil}
    override func resetCursorRects(){super.resetCursorRects();addCursorRect(imageRect,cursor:.crosshair)}
    override func draw(_ dirtyRect:NSRect){
        NSColor.controlBackgroundColor.setFill();bounds.fill();guard let image else{return};NSImage(cgImage:image,size:CGSize(width:image.width,height:image.height)).draw(in:imageRect)
        guard region.valid else{return};let r=imageRect,selected=CGRect(x:r.minX+region.x*r.width,y:r.minY+region.y*r.height,width:region.width*r.width,height:region.height*r.height)
        let mask=NSBezierPath(rect:r);mask.append(NSBezierPath(rect:selected));mask.windingRule = .evenOdd;NSColor.black.withAlphaComponent(0.35).setFill();mask.fill();NSColor.controlAccentColor.setStroke();let outline=NSBezierPath(rect:selected);outline.lineWidth=2;outline.stroke()
    }
}
