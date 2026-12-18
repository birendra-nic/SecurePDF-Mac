import AppKit
import PDFKit

enum DrawingTool:String,CaseIterable,Identifiable,Sendable{
    case read,select,rectangle,ellipse,line,arrow,ink,note
    var id:String{rawValue}
    var title:String{switch self{case .read:return "Read";case .select:return "Select Annotations";case .rectangle:return "Rectangle";case .ellipse:return "Ellipse";case .line:return "Line";case .arrow:return "Arrow";case .ink:return "Freehand";case .note:return "Sticky Note"}}
    var icon:String{switch self{case .read:return "text.cursor";case .select:return "cursorarrow";case .rectangle:return "rectangle";case .ellipse:return "oval";case .line:return "line.diagonal";case .arrow:return "arrow.up.right";case .ink:return "pencil.tip";case .note:return "note.text"}}
}
struct DrawingColor:Codable,Hashable,Sendable{
    var r:Double;var g:Double;var b:Double
    static let blue=Self(r:0.08,g:0.35,b:0.85)
    init(r:Double,g:Double,b:Double){self.r=r;self.g=g;self.b=b}
    init(_ color:NSColor){let c=color.usingColorSpace(.deviceRGB) ?? .systemBlue;r=c.redComponent;g=c.greenComponent;b=c.blueComponent}
    func color(_ opacity:Double=1)->NSColor{NSColor(deviceRed:r,green:g,blue:b,alpha:opacity)}
    var valid:Bool{[r,g,b].allSatisfy{$0.isFinite && (0...1).contains($0)}}
}
struct DrawingStyle:Codable,Hashable,Sendable{
    var stroke=DrawingColor.blue
    var fill=DrawingColor(r:0.9,g:0.96,b:1)
    var filled=false
    var width:Double=2
    var opacity:Double=1
    var valid:Bool{stroke.valid && fill.valid && width.isFinite && (0.5...20).contains(width) && opacity.isFinite && (0.05...1).contains(opacity)}
}
struct DrawingPoint:Codable,Hashable,Sendable{var x:Double;var y:Double}
struct DrawingAnnotation:Codable,Hashable,Identifiable,Sendable{
    var id=UUID()
    var kind:DrawingKind
    var x:Double;var y:Double;var width:Double;var height:Double
    // Unit coordinates inside the unrotated PDF-space rectangle. Page rotation
    // and zoom never alter this model; PDFView performs the coordinate transform.
    var points:[DrawingPoint]=[]
    var style=DrawingStyle()
    var noteContents:String? = nil
    var placement:PlacementContent? = nil
    enum DrawingKind:String,Codable,CaseIterable,Sendable{case rectangle,ellipse,line,arrow,ink,highlight,underline,strikeout,note,addedText,image,visualSignature
        var isPlacement:Bool{self == .addedText || self == .image || self == .visualSignature}
        var isMarkup:Bool{self == .highlight || self == .underline || self == .strikeout}
        var isBasic:Bool{isMarkup || self == .note}
        var title:String{switch self{case .highlight:return "Highlight";case .underline:return "Underline";case .strikeout:return "Strikeout";case .note:return "Sticky Note";case .addedText:return "Text";case .image:return "Image";case .visualSignature:return "Visual Signature";default:return rawValue.capitalized}}
    }
    var pointBudget:Int{points.count+(placement?.strokes.reduce(0,{$0+$1.count}) ?? 0)}
    var rect:CGRect{CGRect(x:x,y:y,width:width,height:height)}
    var valid:Bool{
        guard [x,y,width,height].allSatisfy({$0.isFinite && abs($0)<=1_000_000}),width>=0.5,height>=0.5,width<=14400,height<=14400,style.valid,points.count<=4096,points.allSatisfy({$0.x.isFinite && $0.y.isFinite && (0...1).contains($0.x) && (0...1).contains($0.y)}) else{return false}
        if kind.isPlacement{
            guard let placement,placement.valid,points.isEmpty,noteContents==nil else{return false}
            if kind == .addedText{return placement.text != nil}
            if kind == .image{return placement.png != nil}
            return placement.png != nil || !placement.strokes.isEmpty
        }
        guard placement==nil else{return false}
        if kind == .note{return points.isEmpty && (noteContents?.utf8.count ?? 0)<=8192 && !(noteContents ?? "").trimmingCharacters(in:.whitespacesAndNewlines).isEmpty}
        guard noteContents==nil else{return false}
        if kind.isMarkup{return !points.isEmpty && points.count%4==0}
        return (kind == .rectangle || kind == .ellipse) ? points.isEmpty:kind == .ink ? points.count>=2:points.count==2
    }
    func point(_ p:DrawingPoint)->CGPoint{CGPoint(x:x+p.x*width,y:y+p.y*height)}
    func replacingRect(_ rect:CGRect)->Self{
        var a=self
        if var transform=a.placement?.transform,width>0,height>0{
            let scale=min(rect.width/width,rect.height/height)
            transform.width*=scale;transform.height*=scale;a.placement?.transform=transform
        }
        a.x=rect.minX;a.y=rect.minY;a.width=rect.width;a.height=rect.height;return a
    }
    func canonicalized()->Self{
        func q(_ v:Double)->Double{(v*1000).rounded()/1000}
        var a=self;a.x=q(x);a.y=q(y);a.width=max(0.5,q(width));a.height=max(0.5,q(height));a.style.width=q(style.width)
        a.points=points.map{p in let v=point(p);return DrawingPoint(x:max(0,min(1,(q(v.x)-a.x)/a.width)),y:max(0,min(1,(q(v.y)-a.y)/a.height)))}
        return a
    }
    static func create(tool:DrawingTool,points:[CGPoint],style:DrawingStyle)->Self?{
        guard let kind=DrawingKind(rawValue:tool.rawValue),let first=points.first,let last=points.last else{return nil}
        let values=kind == .ink ? points:[first,last]
        guard values.allSatisfy({$0.x.isFinite && $0.y.isFinite}),values.count<=4096 else{return nil}
        let minX=values.map(\.x).min()!,minY=values.map(\.y).min()!,maxX=values.map(\.x).max()!,maxY=values.map(\.y).max()!
        guard hypot(maxX-minX,maxY-minY)>=3 else{return nil}
        let w=max(0.5,maxX-minX),h=max(0.5,maxY-minY)
        let path=(kind == .rectangle || kind == .ellipse) ? []:values.map{DrawingPoint(x:($0.x-minX)/w,y:($0.y-minY)/h)}
        let a=Self(kind:kind,x:minX,y:minY,width:w,height:h,points:path,style:style)
        return a.valid ? a:nil
    }
}

enum DrawingCodec{
    static let key=PDFAnnotationKey(rawValue:"SecurePDFDrawingV1")
    static let nameKey=PDFAnnotationKey.name
    private static func payload(_ annotation:PDFAnnotation)->DrawingAnnotation?{
        guard let string=annotation.value(forAnnotationKey:key) as? String,string.utf8.count<=6*1024*1024,let data=string.data(using:.utf8),let model=try? JSONDecoder().decode(DrawingAnnotation.self,from:data),model.valid else{return nil}
        return model
    }
    static func read(_ annotation:PDFAnnotation)->DrawingAnnotation?{
        guard let model=payload(annotation),annotation.action==nil,annotation.destination==nil else{return nil}
        // PDFKit may omit /NM on serialization. The versioned payload owns
        // identity; missing names require full geometry/style validation.
        if let name=annotation.value(forAnnotationKey:nameKey) as? String,name != "SecurePDF-"+model.id.uuidString{return nil}
        guard let expected=try? self.rawAnnotation(model),equal(expected,annotation) else{return nil};return model
    }
    static func read(_ page:PDFPage)->[DrawingAnnotation]{page.annotations.compactMap{read($0)}}
    static func annotation(_ model:DrawingAnnotation)throws->PDFAnnotation{
        if model.kind.isPlacement{return try PlacementAppearance.annotation(model)}
        if model.kind.isBasic{return try TextMarkupAppearance.annotation(model)}
        return try rawAnnotation(model)
    }
    private static func rawAnnotation(_ model:DrawingAnnotation)throws->PDFAnnotation{
        guard model.valid else{throw DocumentError.preservation("Drawing geometry or style is invalid. Cancel the gesture and draw inside the page again.")}
        if model.kind.isPlacement{return try PlacementStamp(model)}
        let subtype:PDFAnnotationSubtype
        switch model.kind{case .rectangle:subtype = .square;case .ellipse:subtype = .circle;case .line,.arrow:subtype = .line;case .ink:subtype = .ink;case .highlight:subtype = .highlight;case .underline:subtype = .underline;case .strikeout:subtype = .strikeOut;case .note:subtype = .text;case .addedText,.image,.visualSignature:subtype = .stamp}
        let padding=(model.kind == .line || model.kind == .arrow || model.kind == .ink) ? max(12,model.style.width*5):0
        let bounds=model.rect.insetBy(dx:-padding,dy:-padding)
        let a=PDFAnnotation(bounds:bounds,forType:subtype,withProperties:nil)
        let border=PDFBorder();border.lineWidth=model.style.width;a.border=border
        a.color=model.style.stroke.color(model.style.opacity)
        if model.style.filled && (model.kind == .rectangle || model.kind == .ellipse){a.interiorColor=model.style.fill.color(model.style.opacity)}
        if model.kind == .line || model.kind == .arrow{
            func local(_ p:DrawingPoint)->CGPoint{let v=model.point(p);return CGPoint(x:v.x-bounds.minX,y:v.y-bounds.minY)}
            a.startPoint=local(model.points[0]);a.endPoint=local(model.points[1]);a.startLineStyle = .none;a.endLineStyle=model.kind == .arrow ? .openArrow:.none
        }
        if model.kind == .ink{
            let p=NSBezierPath()
            for (i,v) in model.points.enumerated(){let q=model.point(v),local=CGPoint(x:q.x-bounds.minX,y:q.y-bounds.minY);if i==0{p.move(to:local)}else{p.line(to:local)}}
            a.add(p)
        }
        if model.kind.isMarkup{
            a.quadrilateralPoints=model.points.map{p in let v=model.point(p);return NSValue(point:CGPoint(x:v.x-bounds.minX,y:v.y-bounds.minY))}
        }
        if model.kind == .note{a.contents=model.noteContents;a.iconType = .note;a.isOpen=false}
        a.shouldPrint=true;a.shouldDisplay=true
        if model.kind == .note{
            // Standard Text note icons stay upright when their page rotates.
            // Explicit NoRotate avoids reader-dependent implicit icon anchors.
            let flags=(a.value(forAnnotationKey:.flags) as? NSNumber)?.intValue ?? 0
            a.setValue(NSNumber(value:flags | 16),forAnnotationKey:.flags)
        }
        a.setValue(String(data:try JSONEncoder().encode(model),encoding:.utf8)!,forAnnotationKey:key)
        a.setValue("SecurePDF-"+model.id.uuidString,forAnnotationKey:nameKey)
        return a
    }
    static func apply(_ models:[DrawingAnnotation],to page:PDFPage)throws{
        guard models.count<=1000,Set(models.map(\.id)).count==models.count else{throw DocumentError.preservation("Use at most 1,000 drawings per page.")}
        guard !page.annotations.contains(where:{$0.value(forAnnotationKey:key) != nil && read($0)==nil}) else{throw DocumentError.preservation("An existing SecurePDF drawing has unsupported data. Keep the original PDF.")}
        let prepared=try models.map{try annotation($0)}
        for a in page.annotations where a.value(forAnnotationKey:key) != nil{page.removeAnnotation(a)}
        for a in prepared{page.addAnnotation(a)}
    }
    static func synchronize(from old:[DrawingAnnotation],to next:[DrawingAnnotation],on page:PDFPage)throws{
        let oldByID=Dictionary(uniqueKeysWithValues:old.map{($0.id,$0)})
        let changed=next.filter{oldByID[$0.id] != $0}
        let retained=Set(next.map(\.id)),replace=Set(changed.map(\.id)).union(old.filter{!retained.contains($0.id)}.map(\.id))
        let annotations=try changed.map{try annotation($0)}
        for a in page.annotations{
            let name=a.value(forAnnotationKey:nameKey) as? String
            let id=name.flatMap{$0.hasPrefix("SecurePDF-") ? UUID(uuidString:String($0.dropFirst(10))):nil} ?? payload(a)?.id
            guard let id,replace.contains(id) else{continue}
            page.removeAnnotation(a)
        }
        for a in annotations{page.addAnnotation(a)}
    }
    static func equal(_ a:PDFAnnotation,_ b:PDFAnnotation)->Bool{
        guard let x=payload(a),let y=payload(b),x==y else{return false}
        func rgb(_ c:NSColor?)->[Double]?{guard let c=c?.usingColorSpace(.deviceRGB) else{return nil};return [c.redComponent,c.greenComponent,c.blueComponent]}
        func same(_ x:[Double]?,_ y:[Double]?)->Bool{if x==nil || y==nil{return x==y};return zip(x!,y!).allSatisfy{abs($0-$1)<0.0001}}
        if x.kind == .line || x.kind == .arrow{
            guard hypot(a.startPoint.x-b.startPoint.x,a.startPoint.y-b.startPoint.y)<0.0001,hypot(a.endPoint.x-b.endPoint.x,a.endPoint.y-b.endPoint.y)<0.0001 else{return false}
        }
        if x.kind.isMarkup{
            let p=a.quadrilateralPoints ?? [],q=b.quadrilateralPoints ?? []
            guard p.count==q.count,zip(p,q).allSatisfy({hypot($0.pointValue.x-$1.pointValue.x,$0.pointValue.y-$1.pointValue.y)<0.0001}) else{return false}
        }
        if x.kind == .note{guard a.contents==b.contents,a.iconType==b.iconType else{return false}}
        if x.kind.isPlacement{guard a.contents==b.contents else{return false}}
        if x.kind == .ink{
            func pathData(_ paths:[NSBezierPath])->[Double]{
                var result:[Double]=[]
                for p in paths{result.append(Double(p.elementCount));for i in 0..<p.elementCount{
                    var points=[NSPoint](repeating:.zero,count:3)
                    let kind=p.element(at:i,associatedPoints:&points)
                    result.append(Double(kind.rawValue))
                    let count=kind == .closePath ? 0:kind == .curveTo ? 3:1
                    for v in points.prefix(count){result += [v.x,v.y]}
                }};return result
            }
            let p=pathData(a.paths ?? []),q=pathData(b.paths ?? [])
            guard p.count==q.count,zip(p,q).allSatisfy({abs($0-$1)<0.0001}) else{return false}
        }
        return a.type==b.type && ExportValidation.sameRectangle(a.bounds,b.bounds) && same(rgb(a.color),rgb(b.color)) && same(rgb(a.interiorColor),rgb(b.interiorColor)) && abs((a.border?.lineWidth ?? 0)-(b.border?.lineWidth ?? 0))<0.0001 && a.startLineStyle==b.startLineStyle && a.endLineStyle==b.endLineStyle
    }
}
