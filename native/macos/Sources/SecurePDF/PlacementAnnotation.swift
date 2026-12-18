import AppKit
import PDFKit
import CoreText
import ImageIO
import UniformTypeIdentifiers
import ObjectiveC

// Self-contained local authoring data. Never stores a source path, remote URL,
// executable resource or arbitrary imported PDF in annotation metadata.
struct PlacementContent:Codable,Hashable,Sendable {
    var text:String? = nil
    var font="Helvetica"
    var fontSize=24.0
    var alignment=TextAlignment.left
    var png:Data? = nil
    var strokes:[[DrawingPoint]] = []
    var transform:PlacementTransform? = nil
    var decoration:DecorationRecipe? = nil
    var lockAspect=true
    enum TextAlignment:String,Codable,CaseIterable,Sendable{case left,center,right}
    var decodedPixels:Int{
        guard let png,png.count>=24 else{return 0}
        let b=[UInt8](png.prefix(24));let w=b[16..<20].reduce(0){($0<<8)|Int($1)},h=b[20..<24].reduce(0){($0<<8)|Int($1)}
        guard (1...2048).contains(w),(1...2048).contains(h) else{return Int.max/20000};return w*h
    }
    var valid:Bool{
        guard (transform?.valid ?? true), (decoration?.valid ?? true), font.utf8.count<=160,fontSize.isFinite,(8...144).contains(fontSize),strokes.count<=64,strokes.reduce(0,{$0+$1.count})<=4096,
              strokes.allSatisfy({$0.count>=2 && $0.allSatisfy{$0.x.isFinite && $0.y.isFinite && (0...1).contains($0.x) && (0...1).contains($0.y)}}) else{return false}
        if let text{return png==nil && strokes.isEmpty && text.utf8.count<=8192 && !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && !text.contains("\0")}
        if let png{return strokes.isEmpty && png.count<=4*1024*1024 && png.starts(with:[137,80,78,71,13,10,26,10]) && decodedPixels<=2048*2048}
        return !strokes.isEmpty
    }
}

struct PlacementDraft:Identifiable,Sendable {
    let id=UUID()
    let documentID:UUID
    let revision:UInt64
    let pageID:UUID
    let kind:DrawingAnnotation.DrawingKind
    let crop:CGRect
    let original:DrawingAnnotation?
}
struct PlacementRequest:Sendable {
    let draftID:UUID
    var content:PlacementContent
    var color=DrawingColor(r:0.05,g:0.05,b:0.05)
    var opacity=1.0
    var width=320.0
    var height=120.0
    var imageURL:URL? = nil
}
struct PreparedPlacement:Sendable{let model:DrawingAnnotation;let originalInput:ProtectedSource?}

// PDFKit serializes this native drawing into a standard editable Stamp /AP.
// Reopening in SecurePDF restores authoring controls from validated typed data;
// other readers see ordinary vector text/image/ink appearances, not a screenshot
// of the underlying page. Existing PDF text is never replaced.
final class PlacementStamp:PDFAnnotation {
    let model:DrawingAnnotation
    let frame:CTFrame?
    let image:CGImage?
    init(_ model:DrawingAnnotation)throws{
        self.model=model
        let prepared=try PlacementAppearance.prepareDrawing(model)
        frame=prepared.0;image=prepared.1
        super.init(bounds:model.rect,forType:.stamp,withProperties:nil)
        color=model.style.stroke.color();shouldPrint=true;shouldDisplay=true
        let border=PDFBorder();border.lineWidth=0;self.border=border
        contents=model.kind == .addedText ? model.placement?.text:model.kind.title
        setValue(String(data:try JSONEncoder().encode(model),encoding:.utf8)!,forAnnotationKey:DrawingCodec.key)
        setValue("SecurePDF-"+model.id.uuidString,forAnnotationKey:.name)
    }
    required init?(coder:NSCoder){return nil}
    override func draw(with box:PDFDisplayBox,in context:CGContext){PlacementAppearance.draw(model,frame:frame,image:image,in:context)}

}

enum PlacementAppearance {
    private static var ownerKey:UInt8=0
    private static let appearances:NSCache<NSString,NSData>={let c=NSCache<NSString,NSData>();c.countLimit=32;c.totalCostLimit=16*1024*1024;return c}()
    // PDFKit's custom Stamp serializer subtracts the page CropBox origin.
    // Build the AP once on an uncropped origin-zero private page, then attach
    // that standard appearance to the real PDF-space rectangle. No custom
    // callback is left on a cropped/rotated workspace or export page.
    static func data(_ model:DrawingAnnotation)throws->Data{
        var canonical=model.replacingRect(CGRect(origin:.zero,size:model.rect.size))
        // Repeated page decorations share appearance bytes, not annotation identity.
        if canonical.placement?.decoration != nil{canonical.id=UUID(uuidString:"00000000-0000-0000-0000-000000000000")!}
        let key="\(canonical.id)-\(canonical.hashValue)" as NSString
        if let data=appearances.object(forKey:key){return data as Data}
        let document=PDFDocument(),page=PDFPage()
        page.setBounds(CGRect(origin:.zero,size:canonical.rect.size),for:.mediaBox);document.insert(page,at:0)
        page.addAnnotation(try PlacementStamp(canonical))
        guard let data=document.dataRepresentation(),data.count<=20*1024*1024 else{throw error("The placement appearance is too large. Use a smaller image or text box.")}
        appearances.setObject(data as NSData,forKey:key,cost:data.count);return data
    }
    static func annotation(_ model:DrawingAnnotation)throws->PDFAnnotation{
        guard let owner=PDFDocument(data:try data(model)),let page=owner.page(at:0),let annotation=page.annotations.first else{throw error("The placement appearance could not be reopened. Nothing was changed.")}
        page.removeAnnotation(annotation);annotation.bounds=model.rect
        annotation.setValue(String(data:try JSONEncoder().encode(model),encoding:.utf8)!,forAnnotationKey:DrawingCodec.key)
        annotation.setValue("SecurePDF-"+model.id.uuidString,forAnnotationKey:.name)
        objc_setAssociatedObject(annotation,&ownerKey,owner,.OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return annotation
    }
    private final class Prepared:NSObject{let frame:CTFrame?;let image:CGImage?;init(_ frame:CTFrame?,_ image:CGImage?){self.frame=frame;self.image=image}}
    private static let drawings:NSCache<NSString,Prepared>={let c=NSCache<NSString,Prepared>();c.countLimit=32;c.totalCostLimit=64*1024*1024;return c}()
    static func draw(_ model:DrawingAnnotation,frame:CTFrame?,image:CGImage?,in context:CGContext){
        context.saveGState();defer{context.restoreGState()}
        context.clip(to:model.rect);context.setAlpha(model.style.opacity)
        context.translateBy(x:model.rect.minX,y:model.rect.minY)
        let size:CGSize
        if let t=model.placement?.transform{
            context.translateBy(x:model.width/2,y:model.height/2)
            context.rotate(by:t.angle * .pi/180)
            context.translateBy(x:-t.width/2,y:-t.height/2)
            size=CGSize(width:t.width,height:t.height)
        }else{size=model.rect.size}
        if let frame{context.textMatrix = .identity;CTFrameDraw(frame,context)}
        if let image{context.interpolationQuality = .high;context.draw(image,in:CGRect(origin:.zero,size:size))}
        if let content=model.placement,!content.strokes.isEmpty{
            context.setStrokeColor(model.style.stroke.color().cgColor);context.setLineWidth(2);context.setLineCap(.round);context.setLineJoin(.round)
            for stroke in content.strokes{
                for (i,p) in stroke.enumerated(){let q=CGPoint(x:p.x*model.rect.width,y:p.y*model.rect.height);if i==0{context.move(to:q)}else{context.addLine(to:q)}}
                context.strokePath()
            }
        }
    }
    @MainActor static func drawOnCanvas(_ model:DrawingAnnotation,page:PDFPage,view:PDFView,context:CGContext){
        guard let prepared=try? prepareDrawing(model) else{return}
        let origin=view.convert(CGPoint(x:model.x,y:model.y),from:page)
        let right=view.convert(CGPoint(x:model.x+model.width,y:model.y),from:page)
        let top=view.convert(CGPoint(x:model.x,y:model.y+model.height),from:page)
        context.saveGState();defer{context.restoreGState()}
        context.concatenate(CGAffineTransform(a:(right.x-origin.x)/model.width,b:(right.y-origin.y)/model.width,c:(top.x-origin.x)/model.height,d:(top.y-origin.y)/model.height,tx:origin.x,ty:origin.y))
        draw(model.replacingRect(CGRect(origin:.zero,size:model.rect.size)),frame:prepared.0,image:prepared.1,in:context)
    }
    static func error(_ text:String)->DocumentError{.preservation(text)}
    static var fonts:[String]{["Helvetica","ArialMT","TimesNewRomanPSMT","Courier","KohinoorDevanagari-Regular","DevanagariSangamMN"].filter{NSFont(name:$0,size:24) != nil}}
    static func font(_ content:PlacementContent)throws->NSFont{
        guard let font=NSFont(name:content.font,size:content.fontSize) else{throw error("This font is not available on this Mac. Choose an installed local font and try again.")}
        // OS/2 fsType restricted-license/bitmap-only embedding cannot be used
        // for an editable vector PDF appearance. Absence of OS/2 is not a legal
        // license certification; distribution rights remain the user's choice.
        let ct=CTFontCreateWithName(font.fontName as CFString,content.fontSize,nil)
        if let data=CTFontCopyTable(ct,CTFontTableTag(0x4f532f32),[]) as Data?,data.count>=10{
            let flags=UInt16(data[8])<<8 | UInt16(data[9]);guard flags & 0x0302 == 0 else{throw error("This font restricts vector or subset embedding. Choose Helvetica or another font licensed for PDF embedding.")}
        }
        if let hindi=NSFont(name:"KohinoorDevanagari-Regular",size:content.fontSize){return NSFont(descriptor:font.fontDescriptor.addingAttributes([.cascadeList:[hindi.fontDescriptor]]),size:content.fontSize) ?? font}
        return font
    }
    static func image(_ data:Data)throws->CGImage{
        guard data.count<=4*1024*1024,let source=CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),CGImageSourceGetType(source)==UTType.png.identifier as CFString,
              let properties=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],let w=properties[kCGImagePropertyPixelWidth] as? Int,let h=properties[kCGImagePropertyPixelHeight] as? Int,w>0,h>0,w<=2048,h<=2048,
              let image=CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary) else{throw error("The stored placement image is invalid or exceeds 2,048 pixels per side. Import a smaller local image.")}
        return image
    }
    static func prepareDrawing(_ model:DrawingAnnotation)throws->(CTFrame?,CGImage?){
        guard model.valid,model.kind.isPlacement,let content=model.placement else{throw DocumentError.invalidCommand}
        let key="\(model.id)-\(model.width)-\(model.height)-\(content.hashValue)-\(model.style.stroke.hashValue)" as NSString
        let layoutWidth=content.transform?.width ?? model.width,layoutHeight=content.transform?.height ?? model.height
        if let cached=drawings.object(forKey:key){return (cached.frame,cached.image)}
        if model.kind == .addedText{
            let paragraph=NSMutableParagraphStyle();paragraph.alignment=content.alignment == .left ? .left:content.alignment == .center ? .center:.right
            paragraph.lineBreakMode = .byWordWrapping
            let text=NSAttributedString(string:content.text!,attributes:[.font:try font(content),.foregroundColor:model.style.stroke.color(),.paragraphStyle:paragraph])
            let setter=CTFramesetterCreateWithAttributedString(text),path=CGPath(rect:CGRect(x:2,y:2,width:max(1,layoutWidth-4),height:max(1,layoutHeight-4)),transform:nil)
            let frame=CTFramesetterCreateFrame(setter,CFRange(location:0,length:text.length),path,nil)
            guard CTFrameGetVisibleStringRange(frame).length==text.length else{throw error("The text does not fit in this box. Increase its width/height, reduce font size or shorten the text. Nothing was changed.")}
            drawings.setObject(Prepared(frame,nil),forKey:key,cost:max(1024,text.length*64));return (frame,nil)
        }
        if let png=content.png{let bitmap=try image(png);drawings.setObject(Prepared(nil,bitmap),forKey:key,cost:bitmap.bytesPerRow*bitmap.height);return (nil,bitmap)}
        return (nil,nil)
    }
    static func importedImage(_ url:URL,cancellation:WorkCancellation)throws->(Data,CGSize,ProtectedSource){
        let input=try ImagePDF.prepare(url,cancellation:cancellation);defer{try? FileManager.default.removeItem(at:input.root)}
        guard input.frames.count==1,let frame=input.frames.first else{throw error("Choose a single-frame image for placement. For multi-frame TIFF, export the desired frame as PNG in Preview.")}
        try cancellation.check();let image=try ImagePDF.decode(frame,edge:2048);try cancellation.check()
        guard let c=CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else{throw error("Not enough memory to import the image. Choose a smaller image.")}
        c.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height))
        let data=NSMutableData();guard let bitmap=c.makeImage(),let destination=CGImageDestinationCreateWithData(data,UTType.png.identifier as CFString,1,nil) else{throw DocumentError.invalidPDF}
        CGImageDestinationAddImage(destination,bitmap,nil);guard CGImageDestinationFinalize(destination),data.length<=4*1024*1024 else{throw error("The prepared image exceeds the 4 MiB placement limit. Choose a smaller image or resize it locally in Preview.")}
        try cancellation.check();return (data as Data,CGSize(width:image.width,height:image.height),frame.original)
    }
    static func prepare(_ request:PlacementRequest,draft:PlacementDraft,cancellation:WorkCancellation)throws->PreparedPlacement{
        try cancellation.check();var content=request.content,original:ProtectedSource?,ratio:Double?
        if draft.kind == .addedText{
            guard content.fontSize.isFinite,(8...144).contains(content.fontSize) else{throw error("Choose a text size from 8 to 144 PDF points. No text was added or changed.")}
            guard let text=content.text,!text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,text.utf8.count<=8192 else{throw error("Enter text up to 8,192 UTF-8 bytes, or split it into smaller text boxes.")}
        }
        if let url=request.imageURL{
            let decoded=try importedImage(url,cancellation:cancellation);content.png=decoded.0;content.text=nil;content.strokes=[];ratio=decoded.1.width/decoded.1.height;original=decoded.2
        }else if let png=content.png{let image=try image(png);ratio=Double(image.width)/Double(image.height)}
        var width=request.width,height=request.height
        guard width.isFinite,height.isFinite,(8...14400).contains(width),(8...14400).contains(height) else{throw error("Enter a width and height of at least 8 PDF points within this page.")}
        if draft.original==nil,content.lockAspect,let ratio{height=width/ratio;let fit=min(1,(draft.crop.width-8)/width,(draft.crop.height-8)/height);width*=fit;height*=fit}
        var model=draft.original ?? DrawingAnnotation(kind:draft.kind,x:draft.crop.midX-width/2,y:draft.crop.midY-height/2,width:width,height:height)
        model.width=width;model.height=height;model.placement=content;model.style.stroke=request.color;model.style.opacity=request.opacity
        model=model.canonicalized()
        guard draft.crop.contains(model.rect),model.valid else{throw error("The placement must fit within the visible page. Reduce its width/height or move it away from the page edge.")}
        _ = try data(model);try cancellation.check();return PreparedPlacement(model:model,originalInput:original)
    }
    static func resized(_ model:DrawingAnnotation,opposite:CGPoint,to point:CGPoint,crop:CGRect)->CGRect{
        var w=abs(point.x-opposite.x),h=abs(point.y-opposite.y)
        if model.placement?.lockAspect==true{let ratio=model.width/model.height;w=max(w,h*ratio);h=w/ratio
            let maxW=point.x<opposite.x ? opposite.x-crop.minX:crop.maxX-opposite.x,maxH=point.y<opposite.y ? opposite.y-crop.minY:crop.maxY-opposite.y
            let scale=min(1,maxW/max(0.001,w),maxH/max(0.001,h));w*=scale;h*=scale
        }
        return CGRect(x:point.x<opposite.x ? opposite.x-w:opposite.x,y:point.y<opposite.y ? opposite.y-h:opposite.y,width:w,height:h)
    }
}
