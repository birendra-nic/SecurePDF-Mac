import Foundation
import PDFKit
import ObjectiveC

// The SDK drops annotation /CA and regenerates markup /AP on write. Use a
// deterministic vector Form for owned markup only, both live and persisted.
// No page content, source object or foreign annotation is rewritten.
enum TextMarkupAppearance{
    private static var ownerKey:UInt8=0
    private static let cache:NSCache<NSString,NSData>={let c=NSCache<NSString,NSData>();c.countLimit=128;c.totalCostLimit=8*1024*1024;return c}()
    static func n(_ value:Double)->String{String(format:"%.6f",locale:Locale(identifier:"en_US_POSIX"),value)}
    static func form(_ model:DrawingAnnotation)throws->Data{
        guard model.valid,model.kind.isBasic else{throw DocumentError.invalidCommand}
        let color=model.style.stroke,alpha=model.style.opacity
        var commands="q /GS gs \(n(color.r)) \(n(color.g)) \(n(color.b)) rg \(n(color.r)) \(n(color.g)) \(n(color.b)) RG 1 w 0 J\n"
        if model.kind == .note{
            let w=model.width,h=model.height
            commands += "0.2 0.2 0.2 RG 1 1 m \(n(w-6)) 1 l \(n(w-1)) 6 l \(n(w-1)) \(n(h-1)) l 1 \(n(h-1)) l h B\n"
            commands += "\(n(w-6)) 1 m \(n(w-6)) 6 l \(n(w-1)) 6 l S\n"
            for fraction in [0.35,0.55,0.75]{let y=h*fraction;commands += "4 \(n(y)) m \(n(w-5)) \(n(y)) l S\n"}
        }
        for i in stride(from:0,to:model.points.count,by:4){
            let points=model.points[i..<i+4].map{p in (p.x*model.width,p.y*model.height)}
            if model.kind == .highlight{
                commands += "\(n(points[0].0)) \(n(points[0].1)) m \(n(points[1].0)) \(n(points[1].1)) l \(n(points[3].0)) \(n(points[3].1)) l \(n(points[2].0)) \(n(points[2].1)) l h f\n"
            }else{
                let t=model.kind == .underline ? 0.08:0.5
                let x1=points[2].0+(points[0].0-points[2].0)*t,y1=points[2].1+(points[0].1-points[2].1)*t
                let x2=points[3].0+(points[1].0-points[3].0)*t,y2=points[3].1+(points[1].1-points[3].1)*t
                commands += "\(n(x1)) \(n(y1)) m \(n(x2)) \(n(y2)) l S\n"
            }
        }
        commands += "Q\n"
        let header="<< /Type /XObject /Subtype /Form /FormType 1 /BBox [0 0 \(n(model.width)) \(n(model.height))] /Resources << /ExtGState << /GS << /Type /ExtGState /ca \(n(alpha)) /CA \(n(alpha)) /BM /\(model.kind == .highlight ? "Multiply":"Normal") >> >> >> /Length \(commands.utf8.count) >>\nstream\n"
        return Data((header+commands+"endstream").utf8)
    }
    static func data(_ model:DrawingAnnotation)throws->Data{
        guard model.valid,model.kind.isBasic else{throw DocumentError.invalidCommand}
        let key="\(model.id)-\(model.hashValue)" as NSString
        if let existing=cache.object(forKey:key){return existing as Data}
        let subtype=model.kind == .highlight ? "Highlight":model.kind == .underline ? "Underline":model.kind == .strikeout ? "StrikeOut":"Text"
        func pdfString(_ string:String)->String{
            var bytes=Data([0xFE,0xFF]);for value in string.utf16{bytes.append(UInt8(value>>8));bytes.append(UInt8(value&255))};return "<"+bytes.map{String(format:"%02X",$0)}.joined()+">"
        }
        let json=String(data:try JSONEncoder().encode(model),encoding:.utf8)!
        let metadata=pdfString(json)
        let points=model.points.flatMap{p->[Double] in [model.x+p.x*model.width,model.y+p.y*model.height]}.map(n).joined(separator:" ")
        let extra=model.kind == .note ? "/Contents \(pdfString(model.noteContents ?? "")) /Name /Note":"/QuadPoints [\(points)]"
        let c=model.style.stroke
        let objects=[Data("<< /Type /Catalog /Pages 2 0 R >>".utf8),Data("<< /Type /Pages /Count 1 /Kids [3 0 R] >>".utf8),Data("<< /Type /Page /Parent 2 0 R /MediaBox [\(n(model.x-10)) \(n(model.y-10)) \(n(model.x+model.width+10)) \(n(model.y+model.height+10))] /Resources << >> /Annots [4 0 R] >>".utf8),Data("<< /Type /Annot /Subtype /\(subtype) /Rect [\(n(model.x)) \(n(model.y)) \(n(model.x+model.width)) \(n(model.y+model.height))] /C [\(n(c.r)) \(n(c.g)) \(n(c.b))] /CA \(n(model.style.opacity)) /BS << /W \(n(model.style.width)) >> /F \(model.kind == .note ? 20:4) \(extra) /SecurePDFDrawingV1 \(metadata) /AP << /N 5 0 R >> >>".utf8),try form(model)]
        var data=Data("%PDF-1.7\n".utf8),offsets=[0]
        for (i,object) in objects.enumerated(){offsets.append(data.count);data.append(Data("\(i+1) 0 obj\n".utf8));data.append(object);data.append(Data("\nendobj\n".utf8))}
        let xref=data.count;data.append(Data("xref\n0 6\n0000000000 65535 f \n".utf8));for offset in offsets.dropFirst(){data.append(Data(String(format:"%010d 00000 n \n",offset).utf8))};data.append(Data("trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n\(xref)\n%%EOF\n".utf8));cache.setObject(data as NSData,forKey:key,cost:data.count);return data
    }
    static func annotation(_ model:DrawingAnnotation)throws->PDFAnnotation{
        guard let pdf=PDFDocument(data:try data(model)),let page=pdf.page(at:0),let result=page.annotations.first else{throw failure()}
        // AP resource dictionaries borrow the backing parser. Transfer the
        // annotation out first, then retain that parser on the annotation so
        // PDFKit cannot later dereference freed CGPDF resources. Removing it
        // from the backing page avoids an annotation -> owner -> page cycle.
        page.removeAnnotation(result)
        objc_setAssociatedObject(result,&ownerKey,pdf,.OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return result
    }
    static func failure()->DocumentError{.preservation("Annotation appearance could not be verified. No destination was replaced. Keep the original PDF and use a smaller selection.")}
    static func ascii(_ data:Data)->String{String(String.UnicodeScalarView(data.map{UnicodeScalar(UInt32($0))!}))}
    static func bytes(_ projection:String)throws->Data{
        guard projection.unicodeScalars.allSatisfy({$0.value<=255}) else{throw failure()}
        return Data(projection.unicodeScalars.map{UInt8($0.value)})
    }
    // Lexical mask for bounded native dictionaries: regexes see keys/references,
    // never PDF syntax quoted inside note Contents or metadata strings.
    static func syntax(_ text:String)throws->String{
        var b=[UInt8](try bytes(text)),i=0
        func space(_ start:Int,_ end:Int){for j in start..<end{b[j]=32}}
        while i<b.count{
            if b[i]==40{
                let start=i;i+=1;var depth=1
                while i<b.count && depth>0{let c=b[i];i+=1;if c==92{guard i<b.count else{throw failure()};i+=1}else if c==40{depth+=1}else if c==41{depth-=1}}
                guard depth==0 else{throw failure()};space(start,i)
            }else if b[i]==60 && (i+1>=b.count || b[i+1] != 60){
                let start=i;i+=1;while i<b.count && b[i] != 62{i+=1};guard i<b.count else{throw failure()};i+=1;space(start,i)
            }else if b[i]==60 && i+1<b.count && b[i+1]==60{i+=2}
            else if b[i]==37{let start=i;while i<b.count && b[i] != 10 && b[i] != 13{i+=1};space(start,i)}
            else if i+6<b.count && (i==0 || [9,10,13,32].contains(b[i-1])) && b[i..<i+6].elementsEqual(Array("stream".utf8)) && [10,13].contains(b[i+6]){space(i,b.count);break}
            else{i+=1}
        };return ascii(Data(b))
    }
    static func replace(_ pattern:String,with replacement:String,in text:String)throws->String{
        let mask=try syntax(text),re=try NSRegularExpression(pattern:pattern),value=NSMutableString(string:text)
        for match in re.matches(in:mask,range:NSRange(mask.startIndex...,in:mask)).reversed(){value.replaceCharacters(in:match.range,with:replacement)}
        return value as String
    }
    static func capture(_ pattern:String,_ text:String)->[String]?{
        guard let re=try? NSRegularExpression(pattern:pattern),let m=re.firstMatch(in:text,range:NSRange(text.startIndex...,in:text)) else{return nil}
        return (1..<m.numberOfRanges).map{(text as NSString).substring(with:m.range(at:$0))}
    }
    // Only consumes classic-xref fresh native stages, with independently checked
    // object offsets and bounded dictionaries. Updates existing owned /AP Form
    // objects through a complete final classic xref, not string search
    // over arbitrary page streams or a global rewrite of a user's PDF.
    static func install(in url:URL,models:[DrawingAnnotation],cancellation:WorkCancellation)throws{
        let expected=models.filter{$0.kind.isBasic};guard !expected.isEmpty else{return}
        let file=try FileHandle(forUpdating:url);defer{try? file.close()}
        let size=try file.seekToEnd();guard size<=104857600 else{throw failure()}
        try file.seek(toOffset:size>2048 ? size-2048:0)
        guard let x=capture("startxref\\s+([0-9]+)\\s+%%EOF\\s*$",ascii(try file.readToEnd() ?? Data())),let offset=UInt64(x[0]),offset<size,size-offset<=2*1024*1024 else{throw failure()}
        try file.seek(toOffset:offset);let table=ascii(try file.readToEnd() ?? Data()),lines=table.components(separatedBy:"\n")
        guard lines.count>3,lines[0]=="xref",lines[1].hasPrefix("0 "),let count=Int(lines[1].dropFirst(2)),count<=100000,lines.count>count+2 else{throw failure()}
        var offsets:[Int:UInt64]=[:]
        for i in 1..<count{let f=lines[i+2].split(separator:" ");guard f.count==3,let position=UInt64(f[0]),let generation=Int(f[1]),generation==0 || f[2]=="f" else{throw failure()};if f[2]=="n"{guard position>0,position<offset else{throw failure()};offsets[i]=position}}
        let ordered=offsets.sorted{$0.value<$1.value};var lengths:[Int:Int]=[:]
        for (i,pair) in ordered.enumerated(){lengths[pair.key]=Int((i+1<ordered.count ? ordered[i+1].value:offset)-pair.value)}
        func object(_ id:Int)throws->String{
            guard let at=offsets[id],let length=lengths[id],length>0,length<=1024*1024 else{throw failure()}
            try file.seek(toOffset:at);let value=ascii(try file.read(upToCount:length) ?? Data())
            guard value.hasPrefix("\(id) 0 obj"),value.trimmingCharacters(in:.whitespacesAndNewlines).hasSuffix("endobj") else{throw failure()};return value
        }
        var activeAnnotationIDs=Set<Int>()
        for (id,_) in ordered{
            try cancellation.check();guard let length=lengths[id],length<=1024*1024 else{continue}
            let body=try object(id)
            let mask=try syntax(body)
            guard capture("/Type\\s+/(Page)\\b",mask) != nil else{continue}
            let list:[String]?
            if let direct=capture("/Annots\\s*\\[([^\\]]*)\\]",mask){list=direct}
            else if let reference=capture("/Annots\\s+([0-9]+)\\s+0\\s+R",mask),let arrayID=Int(reference[0]){list=capture("\\[([^\\]]*)\\]",try object(arrayID))}
            else{list=nil}
            if let list{
                let re=try NSRegularExpression(pattern:"([0-9]+)\\s+0\\s+R"),text=list[0]
                for match in re.matches(in:text,range:NSRange(text.startIndex...,in:text)){
                    guard let annotationID=Int((text as NSString).substring(with:match.range(at:1))) else{throw failure()};activeAnnotationIDs.insert(annotationID)
                }
            }else if mask.contains("/Annots"){throw failure()}
        }
        var updates:[Int:DrawingAnnotation]=[:],annotationUpdates:[Int:String]=[:],found:[UUID:Int]=[:]
        let permitted=Dictionary(grouping:expected,by:\.id)
        for (id,_) in ordered{
            guard activeAnnotationIDs.contains(id) else{continue}
            try cancellation.check();guard let length=lengths[id],length<=1024*1024 else{continue}
            let body=try object(id)
            let mask=try syntax(body)
            guard mask.contains("/SecurePDFDrawingV1"),capture("/Type\\s+/(Annot)\\b",mask) != nil else{continue}
            guard let subtype=capture("/Subtype\\s+/(Highlight|Underline|StrikeOut|Text)\\b",mask) else{continue}
            guard let data=try metadata(body),let model=try? JSONDecoder().decode(DrawingAnnotation.self,from:data),model.kind.isBasic else{continue}
            let expectedSubtype=model.kind == .highlight ? "Highlight":model.kind == .underline ? "Underline":model.kind == .strikeout ? "StrikeOut":"Text"
            guard subtype[0]==expectedSubtype else{throw failure()}
            guard model.valid,permitted[model.id]?.allSatisfy({$0==model})==true,
                  let ap=capture("/AP\\s+([0-9]+)\\s+0\\s+R",mask),let dictionaryID=Int(ap[0]),
                  let normal=capture("/N\\s+([0-9]+)\\s+0\\s+R",try object(dictionaryID)),let streamID=Int(normal[0]),
                  (try object(streamID)).contains("/Subtype /Form") else{throw failure()}
            if let previous=updates[streamID],previous != model{throw failure()};updates[streamID]=model;found[model.id,default:0]+=1
            // Use a standard direct dictionary alongside explicit /CA and a
            // PDF 1.7 header; this combined path is verified in both readers.
            var updated=try replace("/AP\\s+[0-9]+\\s+0\\s+R",with:"/AP << /N \(streamID) 0 R >>",in:body)
            // /DA is a FreeText/widget convenience, unused by owned markup.
            // Remove its key/value only; quoted note text is never rewritten.
            if let keyRange=(try syntax(updated)).range(of:"/DA"){
                let ns=NSRange(keyRange,in:updated),suffix=(updated as NSString).substring(from:ns.location+ns.length)
                let white=suffix.prefix{ $0==" " || $0=="\n" || $0=="\r" || $0=="\t" }.count
                let begin=ns.location+ns.length+white
                let raw=[UInt8](try bytes(updated));var end=begin,depth=0
                if begin<raw.count && raw[begin]==40{depth=1;end+=1;while end<raw.count && depth>0{let c=raw[end];end+=1;if c==92{end+=1}else if c==40{depth+=1}else if c==41{depth-=1}};guard depth==0,end<=raw.count else{throw failure()}
                    let mutable=NSMutableString(string:updated);mutable.deleteCharacters(in:NSRange(location:ns.location,length:end-ns.location));updated=mutable as String
                }else{throw failure()}
            }
            updated=try replace("/CA\\s+[-+]?(?:[0-9]+(?:\\.[0-9]*)?|\\.[0-9]+)",with:"",in:updated)
            guard let end=updated.range(of:">>",options:.backwards) else{throw failure()}
            updated.insert(contentsOf:" /CA \(n(model.style.opacity)) ",at:end.lowerBound)
            annotationUpdates[id]=updated
            if model.kind == .note,let popup=capture("/Popup\\s+([0-9]+)\\s+0\\s+R",mask),let popupID=Int(popup[0]){
                let original=try object(popupID)
                guard capture("/Subtype\\s+/(Popup)\\b",original) != nil else{throw failure()}
                annotationUpdates[popupID]=try replace("/Parent\\s+[0-9]+\\s+0\\s+R",with:"/Parent \(id) 0 R",in:original)
            }
        }
        guard expected.count==found.values.reduce(0,+),permitted.allSatisfy({found[$0.key]==$0.value.count}),let root=capture("/Root\\s+([0-9]+\\s+[0-9]+\\s+R)",table) else{throw failure()}
        var positions:[(Int,UInt64)]=[]
        try file.seekToEnd()
        for (id,body) in annotationUpdates.sorted(by:{$0.key<$1.key}){try cancellation.check();let at=try file.offset();try file.write(contentsOf:bytes("\n"+body+"\n"));positions.append((id,at+1))}
        for (id,model) in updates.sorted(by:{$0.key<$1.key}){try cancellation.check();let at=try file.offset();try file.write(contentsOf:Data("\n\(id) 0 obj\n".utf8));try file.write(contentsOf:form(model));try file.write(contentsOf:Data("\nendobj\n".utf8));positions.append((id,at+1))}
        let newXref=try file.offset();var trailer="xref\n0 \(count)\n"
        let revised=Dictionary(uniqueKeysWithValues:positions)
        // A complete classic xref avoids SDK stale-resource behavior seen with
        // chained /Prev tables for rewritten appearance objects. All unchanged
        // offsets/free entries are retained byte-for-byte in the new table.
        for id in 0..<count{
            if let at=revised[id]{trailer += String(format:"%010llu 00000 n \n",at)}
            else{trailer += lines[id+2]+"\n"}
        }
        trailer += "trailer\n<< /Size \(count) /Root \(root[0])"
        if let info=capture("/Info\\s+([0-9]+\\s+[0-9]+\\s+R)",table){trailer += " /Info \(info[0])"}
        if let identifier=capture("/ID\\s*(\\[\\s*<[A-Fa-f0-9]+>\\s*<[A-Fa-f0-9]+>\\s*\\])",table){trailer += " /ID \(identifier[0])"}
        trailer += " >>\nstartxref\n\(newXref)\n%%EOF\n"
        guard (try file.offset())+UInt64(trailer.utf8.count)<=104857600 else{throw failure()};try file.write(contentsOf:Data(trailer.utf8))
        // Transparency/AP requires PDF 1.4+. Upgrade the fixed-width header of
        // this fresh native stage; source/header bytes are never touched.
        try file.seek(toOffset:0)
        guard let header=try file.read(upToCount:8),ascii(header).hasPrefix("%PDF-1.") else{throw failure()}
        try file.seek(toOffset:0);try file.write(contentsOf:Data("%PDF-1.7".utf8))
    }
    // PDFKit currently emits an escaped literal JSON string. Support bounded
    // PDF hex strings too; all other encodings fail closed on this fresh stage.
    static func metadata(_ body:String)throws->Data?{
        let mask=try syntax(body)
        guard let range=mask.range(of:"/SecurePDFDrawingV1") else{return nil}
        let ns=NSRange(range,in:mask),tail=(body as NSString).substring(from:ns.location+ns.length)
        let projected=tail.unicodeScalars
        guard projected.allSatisfy({$0.value<=255}) else{throw failure()}
        let b=projected.map{UInt8($0.value)};var i=0
        while i<b.count && [9,10,13,32].contains(b[i]){i+=1}
        guard i<b.count else{throw failure()};var result=Data()
        if b[i]==60{
            i+=1;var digits="";while i<b.count && b[i] != 62{if ![9,10,13,32].contains(b[i]){digits.append(Character(UnicodeScalar(b[i])))};i+=1;guard digits.count<=1024*1024 else{throw failure()}}
            guard i<b.count,digits.count%2==0 else{throw failure()};var j=digits.startIndex
            while j<digits.endIndex{let end=digits.index(j,offsetBy:2);guard let byte=UInt8(digits[j..<end],radix:16) else{throw failure()};result.append(byte);j=end}
        }else if b[i]==40{
            i+=1;var depth=1
            while i<b.count && depth>0{
                var c=b[i];i+=1
                if c==92{
                    guard i<b.count else{throw failure()};c=b[i];i+=1
                    if c>=48 && c<=55{var value=Int(c-48),n=1;while i<b.count && n<3 && b[i]>=48 && b[i]<=55{value=value*8+Int(b[i]-48);i+=1;n+=1};result.append(UInt8(value&255));continue}
                    if c==10{continue};if c==13{if i<b.count && b[i]==10{i+=1};continue}
                    let escapes:[UInt8:UInt8]=[110:10,114:13,116:9,98:8,102:12];result.append(escapes[c] ?? c)
                }else{if c==40{depth+=1};if c==41{depth-=1};if depth>0{result.append(c)}}
                guard result.count<=512*1024 else{throw failure()}
            };guard depth==0 else{throw failure()}
        }else{throw failure()}
        if result.starts(with:[0xFE,0xFF]){
            guard let string=String(data:result.dropFirst(2),encoding:.utf16BigEndian),let utf8=string.data(using:.utf8) else{throw failure()};return utf8
        }
        return result
    }
}
