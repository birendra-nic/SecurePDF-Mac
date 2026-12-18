import AppKit
import PDFKit

// PDF decimals may round-trip through different binary arithmetic paths. This
// absolute tolerance is one millionth of a PDF point, not a visual resize limit.
enum ExportValidation {
    static let coordinateTolerance: CGFloat = 0.000001
    static func sameRectangle(_ a: CGRect, _ b: CGRect) -> Bool {
        let x = [a.minX,a.minY,a.maxX,a.maxY], y = [b.minX,b.minY,b.maxX,b.maxY]
        return zip(x,y).allSatisfy { $0.isFinite && $1.isFinite && abs($0-$1) <= coordinateTolerance }
    }
    // This SDK writes page boxes to four decimal places. Accept ONLY that
    // deterministic projection, with the same strict comparison and an
    // additional pixel guard in verify(); arbitrary tiny resizes still fail.
    static func nativeDecimalProjection(_ before:CGRect,_ after:CGRect)->Bool{
        let values=[before.minX,before.minY,before.maxX,before.maxY]
        guard values.allSatisfy({$0.isFinite && abs($0)<=1_000_000}) else{return false}
        let rounded=values.map{($0*10000).rounded()/10000}
        let projected=CGRect(x:rounded[0],y:rounded[1],width:rounded[2]-rounded[0],height:rounded[3]-rounded[1])
        return sameRectangle(projected,after)
    }
    enum TextComparison: Equatable { case exact, whitespaceOnly, different }
    static func compareText(_ a: String?, _ b: String?) -> TextComparison {
        if a == b { return .exact }
        // PDFKit invents word spaces during extraction. Never normalize case,
        // punctuation, diacritics, glyphs or their order. Whitespace differences
        // are only a candidate: a separate bounded visual check MUST pass.
        let x = (a ?? "").unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        let y = (b ?? "").unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        return x.elementsEqual(y) ? .whitespaceOnly : .different
    }
    static func verify(_ before: PDFPage, _ after: PDFPage, rotation: Int, pageNumber: Int,
                       cancellation: WorkCancellation) throws {
        try cancellation.check()
        func failure(_ detail: String) -> DocumentError {
            .preservation("Export verification failed on page \(pageNumber): \(detail). No destination was replaced. Keep the original PDF.")
        }
        for (box,name) in [(PDFDisplayBox.mediaBox,"MediaBox"),(.cropBox,"CropBox")] {
            let a=before.bounds(for:box),b=after.bounds(for:box)
            guard a.width > 0, a.height > 0, b.width > 0, b.height > 0 else{throw failure("\(name) geometry changed")}
            if !sameRectangle(a,b){
                guard nativeDecimalProjection(a,b),try visuallyEquivalent(before,after,cancellation:cancellation) else{throw failure("\(name) geometry changed")}
            }
        }
        guard after.rotation == rotation else { throw failure("page rotation changed") }
        guard PreservationPolicy.annotationsMatch(before,after) else { throw failure("annotations changed") }
        switch compareText(before.string,after.string) {
        case .exact: break
        case .different: throw failure("non-whitespace text or reading order changed")
        case .whitespaceOnly:
            guard try visuallyEquivalent(before,after,cancellation:cancellation) else {
                throw failure("text spacing differs and the visual comparison did not pass")
            }
        }
    }
    // Validate edited pages and inferred-whitespace differences with two small rasters,
    // off the main actor; source PDFKit documents belong to the export task.
    // Global + local tile + peak limits prevent white margins from hiding a
    // changed word/gap. Small antialiasing differences from reserialization are
    // allowed; this is a bounded screen-render check, not a fidelity certificate.
    static func visuallyEquivalent(_ before: PDFPage, _ after: PDFPage,
                                   cancellation: WorkCancellation, downsampledImages: Bool = false) throws -> Bool {
        try cancellation.check()
        return try autoreleasepool {
            let aRotation=before.rotation,bRotation=after.rotation
            defer { before.rotation=aRotation; after.rotation=bRotation }
            before.rotation=0; after.rotation=0
            let crop=before.bounds(for:.cropBox),scale=720/max(crop.width,crop.height)
            let size=NSSize(width:max(1,(crop.width*scale).rounded()),height:max(1,(crop.height*scale).rounded()))
            func raster(_ page: PDFPage) throws -> (Int,Int,[UInt8]) {
                try cancellation.check()
                let image = downsampledImages ? nil : page.thumbnail(of:size,for:.cropBox).cgImage(forProposedRect:nil,context:nil,hints:nil)
                guard downsampledImages || image != nil else { throw DocumentError.io("Rendering export verification preview") }
                let w = downsampledImages ? Int(size.width) : image!.width
                let h = downsampledImages ? Int(size.height) : image!.height
                guard w > 0, h > 0, w <= 722, h <= 722 else { throw DocumentError.io("Rendering export verification preview") }
                var bytes=[UInt8](repeating:255,count:w*h*4)
                try bytes.withUnsafeMutableBytes { buffer in
                    guard let context=CGContext(data:buffer.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:w*4,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { throw DocumentError.io("Allocating export verification preview") }
                    context.setFillColor(NSColor.white.cgColor);context.fill(CGRect(x:0,y:0,width:w,height:h))
                    if downsampledImages {
                        // PDFKit thumbnails may use a decoder-specific subsampled
                        // JPEG preview. Draw both full pages with the same high
                        // quality interpolation to compare actual page appearance.
                        context.interpolationQuality = .high
                        context.scaleBy(x: CGFloat(w) / crop.width, y: CGFloat(h) / crop.height)
                        context.translateBy(x: -crop.minX, y: -crop.minY)
                        page.draw(with: .cropBox, to: context)
                    } else if let image {
                        context.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
                    }
                }
                return (w,h,bytes)
            }
            let (w,h,a)=try raster(before), (w2,h2,b)=try raster(after)
            guard w==w2,h==h2 else { return false }
            // Identical native rasters already satisfy every strict pixel/tile
            // limit. Avoid a debug-build per-channel scan on unchanged pages.
            let identical = a.withUnsafeBytes { left in
                b.withUnsafeBytes { right in
                    left.count == right.count && memcmp(left.baseAddress!,right.baseAddress!,left.count) == 0
                }
            }
            if identical { try cancellation.check(); return true }
            let columns=(w+7)/8,rows=(h+7)/8
            var tiles=[Int](repeating:0,count:columns*rows),sum=0
            for y in 0..<h {
                if y % 32 == 0 { try cancellation.check() }
                for x in 0..<w {
                    let offset=(y*w+x)*4
                    for channel in 0..<3 {
                        let difference=abs(Int(a[offset+channel])-Int(b[offset+channel]))
                        if !downsampledImages && difference > 64 { return false }
                        sum += difference; tiles[(y/8)*columns+x/8] += difference
                    }
                }
            }
            guard Double(sum)/Double(w*h*3) <= (downsampledImages ? 4 : 0.25) else { return false }
            for row in 0..<rows { for column in 0..<columns {
                let pixels=min(8,w-column*8)*min(8,h-row*8)
                if tiles[row*columns+column] > (downsampledImages ? 80 : 20)*pixels*3 { return false }
            } }
            return true
        }
    }
}
