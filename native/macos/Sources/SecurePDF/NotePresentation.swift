import AppKit
import PDFKit

// PDFKit's native Text icon uses a different NoRotate anchor on rotated pages.
// The workspace and thumbnails present owned note icons at the standard page
// top-left anchor. Export remains an editable /Text with vector /AP, Unicode
// Contents and NoRotate; no page raster or flattened note is substituted.
enum NotePresentation{
    static func draw(_ model:DrawingAnnotation,in rect:CGRect,context:CGContext){
        guard model.kind == .note,rect.width>0,rect.height>0 else{return}
        context.saveGState();defer{context.restoreGState()}
        context.translateBy(x:rect.minX,y:rect.minY);context.scaleBy(x:rect.width/model.width,y:rect.height/model.height)
        context.setFillColor(model.style.stroke.color(model.style.opacity).cgColor)
        context.setStrokeColor(NSColor(deviceWhite:0.2,alpha:model.style.opacity).cgColor)
        context.setLineWidth(1);context.setLineCap(.butt)
        let w=model.width,h=model.height
        context.move(to:CGPoint(x:1,y:1));context.addLine(to:CGPoint(x:w-6,y:1));context.addLine(to:CGPoint(x:w-1,y:6));context.addLine(to:CGPoint(x:w-1,y:h-1));context.addLine(to:CGPoint(x:1,y:h-1));context.closePath();context.drawPath(using:.fillStroke)
        context.move(to:CGPoint(x:w-6,y:1));context.addLine(to:CGPoint(x:w-6,y:6));context.addLine(to:CGPoint(x:w-1,y:6));context.strokePath()
        for fraction in [0.35,0.55,0.75]{context.move(to:CGPoint(x:4,y:h*fraction));context.addLine(to:CGPoint(x:w-5,y:h*fraction));context.strokePath()}
    }
    @MainActor static func rect(_ model:DrawingAnnotation,on page:PDFPage,in view:PDFView)->CGRect{
        let anchor=view.convert(CGPoint(x:model.x,y:model.y+model.height),from:page)
        return CGRect(x:anchor.x,y:anchor.y-model.height*view.scaleFactor,width:model.width*view.scaleFactor,height:model.height*view.scaleFactor)
    }
    static func overlay(_ image:CGImage,models:[DrawingAnnotation],crop:CGRect,rotation:Int)throws->CGImage{
        let notes=models.filter{$0.kind == .note};guard !notes.isEmpty else{return image}
        guard let c=CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else{throw DocumentError.io("Rendering note previews")}
        c.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height))
        let r=((rotation%360)+360)%360,sideways=r==90 || r==270
        let sx=Double(image.width)/(sideways ? crop.height:crop.width),sy=Double(image.height)/(sideways ? crop.width:crop.height)
        for note in notes{
            let x=note.x-crop.minX,y=note.y+note.height-crop.minY
            let anchor:CGPoint
            switch r{case 90:anchor=CGPoint(x:y*sx,y:(crop.width-x)*sy);case 180:anchor=CGPoint(x:(crop.width-x)*sx,y:(crop.height-y)*sy);case 270:anchor=CGPoint(x:(crop.height-y)*sx,y:x*sy);default:anchor=CGPoint(x:x*sx,y:y*sy)}
            draw(note,in:CGRect(x:anchor.x,y:anchor.y-note.height*sy,width:note.width*sx,height:note.height*sy),context:c)
        }
        guard let result=c.makeImage() else{throw DocumentError.io("Rendering note previews")};return result
    }
    static func preview(_ page:PDFPage,models:[DrawingAnnotation],size:CGSize)throws->CGImage{
        let owned=page.annotations.filter{DrawingCodec.read($0)?.kind == .note},visibility=owned.map(\.shouldDisplay)
        defer{for (a,visible) in zip(owned,visibility){a.shouldDisplay=visible}}
        for a in owned{a.shouldDisplay=false}
        let image=page.thumbnail(of:size,for:.cropBox)
        guard let cg=image.cgImage(forProposedRect:nil,context:nil,hints:nil) else{throw DocumentError.invalidPDF}
        return try overlay(cg,models:models,crop:page.bounds(for:.cropBox),rotation:page.rotation)
    }
}
