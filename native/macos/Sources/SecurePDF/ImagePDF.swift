import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

struct ImageFrame:Identifiable,Sendable {
    let id:UUID
    let fileID:UUID
    let name:String
    let snapshot:URL
    let index:Int
    let size:CGSize // EXIF-oriented pixels
    let original:ProtectedSource
    var rotation=0
}
struct ImageInput:Sendable {
    let root:URL
    let frames:[ImageFrame]
    let bytes:Int
}
enum ImagePaper:String,CaseIterable,Sendable {case a4="A4",letter="US Letter",image="Image size (150 dpi)"}
enum ImageOrientation:String,CaseIterable,Sendable {case automatic="Automatic",portrait="Portrait",landscape="Landscape"}
enum ImageFit:String,CaseIterable,Sendable {case fit="Fit entire image",fill="Fill (crop edges)"}
enum ImageQuality:String,CaseIterable,Sendable {
    case compact="Compact · 150 dpi",balanced="Balanced · 240 dpi",high="High · 300 dpi"
    var dpi:Double{self == .compact ? 150:self == .balanced ? 240:300}
    var jpeg:Double{self == .compact ? 0.65:self == .balanced ? 0.85:0.95}
}
struct ImagePDFOptions:Sendable {
    var paper=ImagePaper.a4
    var orientation=ImageOrientation.automatic
    var margin=18.0
    var fit=ImageFit.fit
    var quality=ImageQuality.balanced
    func pageSize(_ frame:ImageFrame)throws->CGSize {
        guard margin.isFinite,(0...144).contains(margin),frame.rotation % 90 == 0 else {throw ImagePDF.failure("Margins must be from 0 to 144 points (2 inches).")}
        let pixels=frame.rotation % 180 == 0 ? frame.size:CGSize(width:frame.size.height,height:frame.size.width)
        var size=paper == .a4 ? CGSize(width:595.276,height:841.89):paper == .letter ? CGSize(width:612,height:792):CGSize(width:pixels.width*72/150+2*margin,height:pixels.height*72/150+2*margin)
        if paper != .image {
            if orientation == .landscape || (orientation == .automatic && pixels.width>pixels.height){size=CGSize(width:size.height,height:size.width)}
        }else if (orientation == .portrait && size.width>size.height) || (orientation == .landscape && size.width<size.height){size=CGSize(width:size.height,height:size.width)}
        guard size.width>2*margin,size.height>2*margin,size.width<=14400,size.height<=14400 else{throw ImagePDF.failure("Margins leave no image area, or the page exceeds 14,400 points. Choose smaller margins or A4/Letter.")}
        return size
    }
    func imageRect(image:CGSize,page:CGSize)->CGRect {
        let available=CGSize(width:page.width-2*margin,height:page.height-2*margin)
        let factor=fit == .fit ? min(available.width/image.width,available.height/image.height):max(available.width/image.width,available.height/image.height)
        let size=CGSize(width:image.width*factor,height:image.height*factor)
        return CGRect(x:(page.width-size.width)/2,y:(page.height-size.height)/2,width:size.width,height:size.height)
    }
}
enum ImagePDF {
    static let maximumBytes=250*1024*1024
    static let maximumFrames=1000
    static let maximumFiles=200
    static let maximumEdge=4096 // <=16.8 MP, independent of declared source dimensions
    static func failure(_ message:String)->DocumentError{.preservation(message)}
    static func source(_ url:URL)throws->CGImageSource {
        guard let source=CGImageSourceCreateWithURL(url as CFURL,[kCGImageSourceShouldCache:false] as CFDictionary),let type=CGImageSourceGetType(source) as String?,[UTType.jpeg.identifier,UTType.png.identifier,UTType.tiff.identifier,UTType.heic.identifier,"public.heif"].contains(type) else {
            throw failure("Choose a readable JPG, PNG, TIFF or HEIC image. The actual image format could not be decoded; renaming an extension does not convert it.")
        }
        return source
    }
    static func prepare(_ url:URL,cancellation:WorkCancellation)throws->ImageInput {
        guard url.isFileURL else{throw failure("Only local image files can be used.")}
        let access=url.startAccessingSecurityScopedResource();defer{if access{url.stopAccessingSecurityScopedResource()}}
        let original=try ProtectedSource(url:url)
        let bytes=try url.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max
        guard bytes>0,bytes<=104857600 else{throw failure("Each image must be nonempty and at most 100 MiB. Export a smaller local image first.")}
        let root=try SecureFileAccess.workspace()
        do {
            let copy=root.appendingPathComponent("image.input")
            guard FileManager.default.createFile(atPath:copy.path,contents:nil,attributes:[.posixPermissions:0o600]) else{throw DocumentError.io("Staging image")}
            try ExportCoordinator.copyBytes(from:url,to:copy,cancellation:cancellation,progress:{_ in})
            try FileManager.default.setAttributes([.posixPermissions:0o400],ofItemAtPath:copy.path)
            let source=try self.source(copy),type=CGImageSourceGetType(source) as String?
            let count=CGImageSourceGetCount(source)
            guard count>0,count<=maximumFrames else{throw failure("An image must contain 1–1,000 frames. Use a smaller TIFF.")}
            // HEIC auxiliary images and alternate exposures are not extra pages.
            let indices=type == UTType.tiff.identifier ? Array(0..<count):[CGImageSourceGetPrimaryImageIndex(source)]
            let fileID=UUID()
            let frames=try indices.map { index -> ImageFrame in
                try cancellation.check()
                guard index<count,let properties=CGImageSourceCopyPropertiesAtIndex(source,index,nil) as? [CFString:Any],let w=properties[kCGImagePropertyPixelWidth] as? NSNumber,let h=properties[kCGImagePropertyPixelHeight] as? NSNumber else{throw failure("Image dimensions are unavailable. Re-export this image with Photos or Preview.")}
                let width=w.doubleValue,height=h.doubleValue,orientation=(properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                guard width.isFinite,height.isFinite,width>0,height>0,width<=50000,height<=50000,width*height<=200_000_000,(1...8).contains(orientation) else{throw failure("Image dimensions/orientation exceed the safe limit (200 megapixels, 50,000 pixels per side). Resize the image first.")}
                let size=orientation>=5 ? CGSize(width:height,height:width):CGSize(width:width,height:height)
                return ImageFrame(id:UUID(),fileID:fileID,name:url.lastPathComponent+(indices.count>1 ? " · Frame \(index+1)":""),snapshot:copy,index:index,size:size,original:original)
            }
            try cancellation.check()
            return ImageInput(root:root,frames:frames,bytes:bytes)
        }catch{try? FileManager.default.removeItem(at:root);throw error}
    }
    static func decode(_ frame:ImageFrame,edge:Int)throws->CGImage {
        let source=try self.source(frame.snapshot)
        var options:[CFString:Any]=[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,kCGImageSourceThumbnailMaxPixelSize:max(1,min(maximumEdge,edge)),kCGImageSourceShouldCacheImmediately:true,kCGImageSourceShouldAllowFloat:false]
        if #available(macOS 14.0,*){options[kCGImageSourceDecodeRequest]=kCGImageSourceDecodeToSDR}
        guard let image=CGImageSourceCreateThumbnailAtIndex(source,frame.index,options as CFDictionary),image.width<=maximumEdge,image.height<=maximumEdge else{throw failure("Image decoding failed. For HEIC, export the original locally from Photos (not an iCloud placeholder), or save a JPEG/PNG copy in Preview. No online converter is used.")}
        return image
    }
    static func opaque(_ image:CGImage,rotation:Int)throws->CGImage {
        let side=rotation % 180 != 0,w=side ? image.height:image.width,h=side ? image.width:image.height
        guard let space=CGColorSpace(name:CGColorSpace.sRGB),let c=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else{throw failure("Not enough memory to prepare an image. Choose Compact quality or smaller images.")}
        c.setFillColor(CGColor(gray:1,alpha:1));c.fill(CGRect(x:0,y:0,width:w,height:h))
        c.translateBy(x:CGFloat(w)/2,y:CGFloat(h)/2);c.rotate(by:-CGFloat(((rotation%360)+360)%360) * .pi / 180)
        c.draw(image,in:CGRect(x:-CGFloat(image.width)/2,y:-CGFloat(image.height)/2,width:CGFloat(image.width),height:CGFloat(image.height)))
        guard let result=c.makeImage() else{throw failure("Preparing image colors failed.")};return result
    }
    static func encoded(_ image:CGImage,quality:Double)throws->CGImage {
        let data=NSMutableData()
        guard let target=CGImageDestinationCreateWithData(data,UTType.jpeg.identifier as CFString,1,nil) else{throw failure("The local JPEG encoder is unavailable.")}
        CGImageDestinationAddImage(target,image,[kCGImageDestinationLossyCompressionQuality:quality] as CFDictionary)
        guard CGImageDestinationFinalize(target),let source=CGImageSourceCreateWithData(data,nil),let decoded=CGImageSourceCreateImageAtIndex(source,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary) else{throw failure("Encoding image quality failed.")}
        return decoded
    }
    static func export(_ frames:[ImageFrame],options:ImagePDFOptions,to destination:URL,protecting:[ProtectedSource]=[],cancellation:WorkCancellation,progress:@escaping @Sendable(Double)->Void,beforePage:((Int)throws->Void)?=nil)throws {
        guard !frames.isEmpty,frames.count<=maximumFrames,Set(frames.map(\.id)).count==frames.count else{throw failure("Choose 1–1,000 image pages.")}
        let sizes=try frames.map{try options.pageSize($0)}
        try AtomicOutput.write(to:destination,source:nil,protectedCopies:frames.map(\.original)+protecting,cancellation:cancellation){ stage in
            guard let consumer=CGDataConsumer(url:stage as CFURL),let pdf=CGContext(consumer:consumer,mediaBox:nil,[kCGPDFContextCreator:"SecurePDF · local image creation"] as CFDictionary) else{throw DocumentError.io("Creating image PDF")}
            var closed=false;defer{if !closed{pdf.closePDF()}}
            for (index,frame) in frames.enumerated(){
                try beforePage?(index);try cancellation.check()
                try autoreleasepool {
                    let size=sizes[index],area=CGSize(width:size.width-2*options.margin,height:size.height-2*options.margin)
                    let edge=Int(min(Double(maximumEdge),ceil(max(area.width,area.height)*options.quality.dpi/72)))
                    let decoded=try decode(frame,edge:edge);try cancellation.check()
                    let image=try encoded(opaque(decoded,rotation:frame.rotation),quality:options.quality.jpeg);try cancellation.check()
                    var box=CGRect(origin:.zero,size:size)
                    let boxData=Data(bytes:&box,count:MemoryLayout<CGRect>.size)
                    pdf.beginPDFPage([kCGPDFContextMediaBox:boxData] as CFDictionary)
                    pdf.setFillColor(CGColor(gray:1,alpha:1));pdf.fill(box)
                    pdf.saveGState();pdf.clip(to:box.insetBy(dx:options.margin,dy:options.margin));pdf.interpolationQuality = .high
                    pdf.draw(image,in:options.imageRect(image:CGSize(width:image.width,height:image.height),page:size));pdf.restoreGState();pdf.endPDFPage()
                }
                guard (try stage.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0)<=104857600 else{throw failure("The PDF exceeds the 100 MiB editor limit. Choose Compact quality, fewer pages or split the images into smaller jobs.")}
                progress(Double(index+1)/Double(frames.count)*0.85)
            }
            pdf.closePDF();closed=true;try cancellation.check()
            guard (try stage.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max)<=104857600,let reopened=CGPDFDocument(stage as CFURL),reopened.numberOfPages==frames.count else{throw failure("Created PDF could not be reopened within the 100 MiB editor limit. Nothing was replaced.")}
            for (index,size) in sizes.enumerated(){
                try cancellation.check()
                try autoreleasepool {
                    guard let page=reopened.page(at:index+1),abs(page.getBoxRect(.mediaBox).width-size.width)<0.01,abs(page.getBoxRect(.mediaBox).height-size.height)<0.01,let space=CGColorSpace(name:CGColorSpace.sRGB),let c=CGContext(data:nil,width:128,height:128,bitsPerComponent:8,bytesPerRow:0,space:space,bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue) else{throw failure("Created PDF geometry/render verification failed. No destination was replaced.")}
                    c.concatenate(page.getDrawingTransform(.mediaBox,rect:CGRect(x:0,y:0,width:128,height:128),rotate:0,preserveAspectRatio:true));c.drawPDFPage(page)
                    guard c.makeImage() != nil else{throw failure("Created PDF render verification failed.")}
                }
                progress(0.85+Double(index+1)/Double(frames.count)*0.15)
            }
        }
    }
}
