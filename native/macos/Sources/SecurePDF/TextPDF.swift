import AppKit
import CoreText
import PDFKit

struct TextNotice:Hashable,Sendable {let message:String}
struct TextPDFOptions:Sendable,Equatable {
    var paper=ImagePaper.a4
    var landscape=false
    var margin=36.0
    var font="Helvetica"
    var size=12.0
    var spacing=1.2
    var pageNumbers=true
    var wrapWords=true
    var pageSize:CGSize{let s=paper == .letter ? CGSize(width:612,height:792):CGSize(width:595.276,height:841.89);return landscape ? CGSize(width:s.height,height:s.width):s}
    func validate()throws{
        guard paper != .image,margin.isFinite,(18...144).contains(margin),size.isFinite,(8...48).contains(size),spacing.isFinite,(1...2).contains(spacing),pageSize.width-2*margin>=100,pageSize.height-2*margin>=100 else{throw TextPDF.error("Use 18–144 point margins, an 8–48 point font and 1–2 line spacing; keep at least 100 points of text area.")}
        guard font=="System" || NSFont(name:font,size:size) != nil else{throw TextPDF.error("The selected font is not installed. Choose an available local font.")}
    }
}
final class TextInput:@unchecked Sendable {
    let name:String
    let original:ProtectedSource
    let root:URL
    let content:NSAttributedString
    let notices:[TextNotice]
    let assets:[ImageInput]
    let resources:[ProtectedSource]
    init(name:String,original:ProtectedSource,root:URL,content:NSAttributedString,notices:[TextNotice],assets:[ImageInput],resources:[ProtectedSource]=[]){
        self.name=name;self.original=original;self.root=root;self.content=content.copy() as! NSAttributedString;self.notices=notices;self.assets=assets;self.resources=resources
    }
    deinit{let roots=[root]+assets.map(\.root);Task.detached{for root in roots{try? FileManager.default.removeItem(at:root)}}}
}
final class TextImage:NSObject {
    let frame:ImageFrame
    init(_ frame:ImageFrame){self.frame=frame}
}
final class TextImageRun {
    let image:TextImage
    let size:CGSize
    init(_ image:TextImage,size:CGSize){self.image=image;self.size=size}
}
struct TextPage {let frame:CTFrame?;let range:NSRange}
struct TextPagination {
    let text:NSAttributedString
    let pages:[TextPage]
    let size:CGSize
}
enum TextPDF {
    static let attachment=NSAttributedString.Key("SecurePDFLocalImage")
    static let maximumCharacters=500_000
    static func error(_ message:String)->DocumentError{.preservation(message)}
    static func decode(_ data:Data)throws->String {
        let bytes=[UInt8](data.prefix(4));let encoding:String.Encoding
        if bytes.starts(with:[0xff,0xfe,0,0]) || bytes.starts(with:[0,0,0xfe,0xff]){encoding = .utf32}
        else if bytes.starts(with:[0xff,0xfe]) || bytes.starts(with:[0xfe,0xff]){encoding = .utf16}
        else{encoding = .utf8}
        guard !(encoding == .utf16 && data.count % 2 != 0),!(encoding == .utf32 && data.count % 4 != 0),let string=String(data:data,encoding:encoding),!string.contains("\0") else{throw error("Text encoding is unsupported or damaged. Save a local UTF-8 or BOM-marked UTF-16/UTF-32 copy, then try again.")}
        return string.replacingOccurrences(of:"\u{feff}",with:"").replacingOccurrences(of:"\r\n",with:"\n").replacingOccurrences(of:"\r",with:"\n")
    }
    static func load(_ url:URL,assetFolder:URL?=nil,cancellation:WorkCancellation)throws->TextInput {
        guard url.isFileURL,["txt","rtf","html","htm"].contains(url.pathExtension.lowercased()) else{throw error("Choose a local TXT, RTF or HTML file.")}
        let access=url.startAccessingSecurityScopedResource();defer{if access{url.stopAccessingSecurityScopedResource()}}
        let original=try ProtectedSource(url:url),root=try SecureFileAccess.workspace()
        var assets:[ImageInput]=[],resources:[ProtectedSource]=[]
        do{
            guard let bytes=try url.resourceValues(forKeys:[.fileSizeKey]).fileSize,bytes>0,bytes<=8*1024*1024 else{throw error("Choose a nonempty text/HTML/RTF file of at most 8 MiB.")}
            let copy=root.appendingPathComponent("source.input");FileManager.default.createFile(atPath:copy.path,contents:nil,attributes:[.posixPermissions:0o600])
            try ExportCoordinator.copyBytes(from:url,to:copy,cancellation:cancellation,progress:{_ in});try cancellation.check()
            try FileManager.default.setAttributes([.posixPermissions:0o400],ofItemAtPath:copy.path)
            let data=try Data(contentsOf:copy),content:NSAttributedString;var notices:[TextNotice]=[]
            switch url.pathExtension.lowercased(){
            case "rtf":
                guard data.starts(with:Data("{\\rtf".utf8)) else{throw error("This file is not valid RTF. Re-export it as RTF or UTF-8 text.")}
                // RTF text import only. Objects, pictures and field instructions are
                // rejected before invoking the native reader; no external resolver.
                let raw=String(decoding:data,as:UTF8.self)
                if let re=try? NSRegularExpression(pattern:"\\\\(?:object|objdata|field|pict|filetbl|fontemb|fontfile)\\b",options:.caseInsensitive),re.firstMatch(in:raw,range:NSRange(raw.startIndex...,in:raw)) != nil{throw error("RTF embedded objects/images/fields are not supported by this text-only importer. Export a text-only RTF or TXT copy; keep the original.")}
                content=try NSAttributedString(data:data,options:[.documentType:NSAttributedString.DocumentType.rtf],documentAttributes:nil)
                let definitions=try NSRegularExpression(pattern:"\\\\f[0-9]+[^;{}]*;")
                for match in definitions.matches(in:raw,range:NSRange(raw.startIndex...,in:raw)).prefix(100){
                    let name=(raw as NSString).substring(with:match.range).replacingOccurrences(of:"\\\\[a-zA-Z]+-?[0-9]* ?",with:"",options:.regularExpression).trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:";")))
                    if !name.isEmpty,NSFont(name:name,size:12)==nil,!NSFontManager.shared.availableFontFamilies.contains(name){notices.append(TextNotice(message:"Missing RTF font: \(String(name.prefix(120))). The selected PDF font/native fallback will be used."))}
                }
                if raw.contains("\\fonttbl"){notices.append(TextNotice(message:"RTF fonts use installed macOS fonts and native fallback. The selected PDF font replaces the base family while retaining bold/italic and relative sizes."))}
            case "html","htm":
                let parser=SafeHTML(assetRoot:assetFolder ?? url.deletingLastPathComponent(),cancellation:cancellation)
                do{content=try parser.parse(decode(data))}catch{for asset in parser.assets{try? FileManager.default.removeItem(at:asset.root)};throw error}
                assets=parser.assets;notices=parser.notices;resources=parser.protectedResources
            default:content=NSAttributedString(string:try decode(data))
            }
            guard content.length<=maximumCharacters else{throw error("The text exceeds 500,000 UTF-16 units. Split it into smaller files.")}
            guard !content.string.trimmingCharacters(in:.whitespacesAndNewlines.union(.controlCharacters)).isEmpty else{throw error("No printable content was found. Add text or supported local images before creating a PDF.")}
            try cancellation.check()
            return TextInput(name:url.lastPathComponent,original:original,root:root,content:content,notices:notices,assets:assets,resources:resources)
        }catch{try? FileManager.default.removeItem(at:root);for asset in assets{try? FileManager.default.removeItem(at:asset.root)};throw error}
    }
    static func styled(_ input:TextInput,options:TextPDFOptions)throws->NSAttributedString {
        try options.validate()
        let result=NSMutableAttributedString(attributedString:input.content),range=NSRange(location:0,length:input.content.length)
        input.content.enumerateAttributes(in:range){attributes,part,_ in
            var attributes=attributes
            let old=attributes[.font] as? NSFont
            let factor=max(0.5,min(3,(old?.pointSize ?? 12)/12))
            var font=options.font=="System" ? NSFont(name:"Helvetica",size:options.size*factor)!:NSFont(name:options.font,size:options.size*factor)!
            if let old{let traits=NSFontManager.shared.traits(of:old).intersection([.boldFontMask,.italicFontMask]);font=NSFontManager.shared.convert(font,toHaveTrait:traits)}
            // Explicit public Devanagari cascade avoids the OS private Type1
            // .SFDevanagari fallback, whose ligatures lack complete ToUnicode.
            if let devanagari=NSFont(name:"KohinoorDevanagari-Regular",size:font.pointSize){
                let descriptor=font.fontDescriptor.addingAttributes([.cascadeList:[devanagari.fontDescriptor]])
                font=NSFont(descriptor:descriptor,size:font.pointSize) ?? font
            }
            attributes[.font]=font;attributes[.foregroundColor]=attributes[.foregroundColor] ?? NSColor.black
            let paragraph=(attributes[.paragraphStyle] as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
            paragraph.lineHeightMultiple=options.spacing;paragraph.lineBreakMode=options.wrapWords ? .byWordWrapping:.byCharWrapping;paragraph.paragraphSpacing=max(4,options.size*0.35)
            attributes[.paragraphStyle]=paragraph
            if let image=attributes[attachment] as? TextImage {
                let available=CGSize(width:options.pageSize.width-options.margin*2,height:options.pageSize.height-options.margin*2)
                let pixels=image.frame.size,factor=min(available.width/pixels.width,available.height*0.8/pixels.height,1)
                let value=TextImageRun(image,size:CGSize(width:pixels.width*factor,height:pixels.height*factor))
                var callbacks=CTRunDelegateCallbacks(version:kCTRunDelegateVersion1,dealloc:{pointer in Unmanaged<TextImageRun>.fromOpaque(pointer).release()},getAscent:{Unmanaged<TextImageRun>.fromOpaque($0).takeUnretainedValue().size.height},getDescent:{_ in 0},getWidth:{Unmanaged<TextImageRun>.fromOpaque($0).takeUnretainedValue().size.width})
                let pointer=Unmanaged.passRetained(value).toOpaque()
                if let delegate=CTRunDelegateCreate(&callbacks,pointer){attributes[NSAttributedString.Key(kCTRunDelegateAttributeName as String)]=delegate}else{Unmanaged<TextImageRun>.fromOpaque(pointer).release()}
            }
            result.setAttributes(attributes,range:part)
        }
        return result
    }
    static func paginate(_ input:TextInput,options:TextPDFOptions,cancellation:WorkCancellation,progress:@Sendable(Double)->Void={_ in})throws->TextPagination{
        let text=try styled(input,options:options),plain=text.string as NSString,size=options.pageSize
        let path=CGPath(rect:CGRect(x:options.margin,y:options.margin,width:size.width-2*options.margin,height:size.height-2*options.margin),transform:nil)
        let setter=CTFramesetterCreateWithAttributedString(text),breaks=plain.components(separatedBy:"\u{000c}")
        var pages:[TextPage]=[],offset=0
        for section in breaks{
            let length=(section as NSString).length,end=offset+length
            if length==0{pages.append(TextPage(frame:nil,range:NSRange(location:offset,length:0)))}
            while offset<end{
                try cancellation.check()
                let frame=CTFramesetterCreateFrame(setter,CFRange(location:offset,length:end-offset),path,nil),visible=CTFrameGetVisibleStringRange(frame)
                guard visible.length>0 else{throw error("Text cannot fit within the chosen margins/font. Reduce font size or margins.")}
                pages.append(TextPage(frame:frame,range:NSRange(location:offset,length:visible.length)));offset+=visible.length
                guard pages.count<=1000 else{throw error("The result exceeds 1,000 pages. Reduce font size/margins or split the input.")}
                progress(Double(offset)/Double(max(1,text.length)))
            }
            offset=end+1
        }
        guard pages.count<=1000 else{throw error("The result exceeds 1,000 pages. Split the input.")}
        return TextPagination(text:text,pages:pages,size:size)
    }
    // Core Text writes visual glyph order for Indic runs. Native PDF readers
    // do not consistently recover logical matra order from that stream. Keep
    // the shaped appearance as vector outlines and write a directly mapped,
    // invisible Unicode glyph run in logical order at the same word positions.
    // Latin runs remain ordinary text; there is no bitmap text/OCR fallback.
    static func draw(_ page:TextPage,text:NSAttributedString,in context:CGContext,cancellation:WorkCancellation)throws{
        guard let frame=page.frame else{return}
        context.textMatrix = .identity
        let bounds=CTFrameGetPath(frame).boundingBox
        let lines=CTFrameGetLines(frame) as! [CTLine];var origins=Array(repeating:CGPoint.zero,count:lines.count);CTFrameGetLineOrigins(frame,CFRange(location:0,length:0),&origins)
        for (index,line) in lines.enumerated(){
            let origin=CGPoint(x:bounds.minX+origins[index].x,y:bounds.minY+origins[index].y)
            for run in CTLineGetGlyphRuns(line) as! [CTRun]{
                try cancellation.check()
                let attributes=CTRunGetAttributes(run) as NSDictionary,r=CTRunGetStringRange(run)
                if let image=attributes[attachment.rawValue] as? TextImage {
                    try autoreleasepool{
                        guard let delegate=attributes[kCTRunDelegateAttributeName] else{return}
                        let value=Unmanaged<TextImageRun>.fromOpaque(CTRunDelegateGetRefCon(delegate as! CTRunDelegate)).takeUnretainedValue()
                        let source=try ImagePDF.decode(image.frame,edge:2048),x=CTLineGetOffsetForStringIndex(line,r.location,nil)
                        context.draw(try ImagePDF.opaque(source,rotation:0),in:CGRect(x:origin.x+x,y:origin.y,width:value.size.width,height:value.size.height))
                    };continue
                }
                let source=(text.string as NSString).substring(with:NSRange(location:r.location,length:r.length))
                guard source.unicodeScalars.contains(where:{(0x0900...0x097f).contains($0.value)}) else{
                    context.textPosition=origin;CTRunDraw(run,context,CFRange(location:0,length:0));continue
                }
                let font=attributes[kCTFontAttributeName] as! CTFont,count=CTRunGetGlyphCount(run)
                var glyphs=Array(repeating:CGGlyph(0),count:count),positions=Array(repeating:CGPoint.zero,count:count)
                CTRunGetGlyphs(run,CFRange(location:0,length:0),&glyphs);CTRunGetPositions(run,CFRange(location:0,length:0),&positions)
                let color=(attributes[NSAttributedString.Key.foregroundColor.rawValue] as? NSColor)?.cgColor ?? CGColor(gray:0,alpha:1)
                context.saveGState();context.setFillColor(color)
                for i in 0..<count{
                    if let path=CTFontCreatePathForGlyph(font,glyphs[i],nil){context.saveGState();context.translateBy(x:origin.x+positions[i].x,y:origin.y+positions[i].y);context.addPath(path);context.fillPath();context.restoreGState()}
                }
                let width=CGFloat(CTRunGetTypographicBounds(run,CFRange(location:0,length:0),nil,nil,nil))
                let x0=min(CTLineGetOffsetForStringIndex(line,r.location,nil),CTLineGetOffsetForStringIndex(line,r.location+r.length,nil))
                guard let localFont=NSFont(name:"DevanagariSangamMN",size:CTFontGetSize(font)) else{context.restoreGState();throw error("The local Devanagari Sangam font is unavailable. Restore the macOS font before exporting selectable Hindi.")}
                let logicalFont=CTFontCreateWithName(localFont.fontName as CFString,localFont.pointSize,nil)
                var chars=Array(source.utf16),logical=Array(repeating:CGGlyph(0),count:source.utf16.count)
                guard CTFontGetGlyphsForCharacters(logicalFont,&chars,&logical,chars.count) else{context.restoreGState();throw error("The chosen font cannot encode this Hindi run as selectable text. Choose Kohinoor Devanagari or another installed font.")}
                if let underline=attributes[NSAttributedString.Key.underlineStyle.rawValue] as? NSNumber,underline.intValue != 0{
                    context.setStrokeColor(color);context.setLineWidth(max(0.5,CTFontGetUnderlineThickness(font)));let y=origin.y+CTFontGetUnderlinePosition(font);context.move(to:CGPoint(x:origin.x+x0,y:y));context.addLine(to:CGPoint(x:origin.x+x0+width,y:y));context.strokePath()
                }
                var advances=Array(repeating:CGSize.zero,count:logical.count)
                CTFontGetAdvancesForGlyphs(logicalFont,.horizontal,logical,&advances,logical.count)
                let weights=advances.map{max(0.1,$0.width)},total=max(0.1,weights.reduce(0,+));var pen:CGFloat=0
                let logicalPositions=weights.map{weight->CGPoint in defer{pen+=weight};return CGPoint(x:origin.x+x0+pen/total*width,y:origin.y)}
                context.textPosition = .zero;context.setTextDrawingMode(.invisible);context.setFont(CTFontCopyGraphicsFont(logicalFont,nil));context.setFontSize(CTFontGetSize(logicalFont));context.showGlyphs(logical,at:logicalPositions);context.restoreGState()
            }
        }
    }
    @discardableResult static func export(_ input:TextInput,options:TextPDFOptions,to destination:URL,protecting:[ProtectedSource]=[],cancellation:WorkCancellation,progress:@escaping @Sendable(Double)->Void,beforePage:((Int)throws->Void)?=nil)throws->Int{
        let pagination=try paginate(input,options:options,cancellation:cancellation,progress:{progress($0*0.3)})
        try AtomicOutput.write(to:destination,source:input.original,protectedCopies:protecting+input.resources+input.assets.flatMap{$0.frames.map(\.original)},cancellation:cancellation){stage in
            guard let consumer=CGDataConsumer(url:stage as CFURL),let pdf=CGContext(consumer:consumer,mediaBox:nil,[kCGPDFContextCreator:"SecurePDF · local text creation"] as CFDictionary) else{throw DocumentError.io("Creating text PDF")}
            var closed=false;defer{if !closed{pdf.closePDF()}}
            for (index,page) in pagination.pages.enumerated(){
                try beforePage?(index);try cancellation.check()
                try autoreleasepool{
                    var box=CGRect(origin:.zero,size:pagination.size);let data=Data(bytes:&box,count:MemoryLayout<CGRect>.size)
                    pdf.beginPDFPage([kCGPDFContextMediaBox:data] as CFDictionary);pdf.setFillColor(CGColor(gray:1,alpha:1));pdf.fill(box)
                    try draw(page,text:pagination.text,in:pdf,cancellation:cancellation)
                    if options.pageNumbers{let footer=CTLineCreateWithAttributedString(NSAttributedString(string:"Page \(index+1) of \(pagination.pages.count)",attributes:[.font:NSFont(name:"Helvetica",size:9)!,.foregroundColor:NSColor.darkGray]));let width=CTLineGetTypographicBounds(footer,nil,nil,nil);pdf.textPosition=CGPoint(x:(box.width-width)/2,y:max(8,options.margin/2-4));CTLineDraw(footer,pdf)}
                    pdf.endPDFPage()
                };progress(0.3+Double(index+1)/Double(pagination.pages.count)*0.55)
            }
            pdf.closePDF();closed=true;try cancellation.check()
            try NativePDFOutput.repairReservedSlots(stage)
            guard (try stage.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max)<=104857600,let check=PDFDocument(url:stage),check.pageCount==pagination.pages.count else{throw error("Created PDF could not reopen within the editor's 100 MiB limit. Nothing was replaced.")}
            for (index,page) in pagination.pages.enumerated(){
                try cancellation.check()
                try autoreleasepool{
                    guard let output=check.page(at:index),abs(output.bounds(for:.mediaBox).width-pagination.size.width)<0.01,abs(output.bounds(for:.mediaBox).height-pagination.size.height)<0.01 else{throw error("Created page geometry changed. Nothing was replaced.")}
                    let expected=(pagination.text.string as NSString).substring(with:page.range)
                    let extracted=(output.string ?? "").replacingOccurrences(of:"Page \(index+1) of \(pagination.pages.count)",with:"")
                    if expected.unicodeScalars.contains(where:CharacterSet.letters.contains),!extracted.unicodeScalars.contains(where:CharacterSet.letters.contains){throw error("Selectable text verification failed. Choose another local font.")}
                    _=output.thumbnail(of:CGSize(width:128,height:160),for:.mediaBox)
                };progress(0.85+Double(index+1)/Double(pagination.pages.count)*0.15)
            }
        };return pagination.pages.count
    }
}
