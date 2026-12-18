import Foundation
import PDFKit

struct LogicalWord: Decodable, Sendable {
    let text: String
    let start: Int
    let length: Int
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}
struct LogicalTextRun:Decodable,Sendable{let text:String;let matrix:[Double];let size:Double;let words:[LogicalWord]?}
struct LogicalTextPage:Decodable,Sendable{let text:String;let runs:[LogicalTextRun];let actualTextSpans:Int}
struct LogicalTextIndex:Decodable,Sendable{let version:Int;let pages:[LogicalTextPage]}
struct LogicalTextMatch:Sendable{let position:Int;let boxes:[PageRectangle]}

enum OfficeTextCompatibility{
    static func containsPositionedEdits(_ pdf: PDFDocument) -> Bool {
        (pdf.documentAttributes?[PDFDocumentAttribute.producerAttribute] as? String)?.contains("SecurePDF Positioned Text") == true
    }

    static func applies(_ pdf:PDFDocument)->Bool{
        let producer=pdf.documentAttributes?[PDFDocumentAttribute.producerAttribute] as? String ?? ""
        return producer.localizedCaseInsensitiveContains("LibreOffice") || producer.contains("SecurePDF Shaped Text") || containsPositionedEdits(pdf)
    }
    static func failure(_ error:Error)->DocumentError{
        if let e=error as? EngineError,case .failed(let code)=e{return .preservation("Offline Office PDF text processing could not complete (\(code)). Keep the original; use a smaller PDF or rebuild the bundled engine. No destination was replaced.")}
        return .preservation("Offline Office PDF text processing is unavailable. Keep the original and check the bundled processing engine; no destination was replaced.")
    }
    static func execute(_ command:String,root:URL,resources:URL?,cancellation:WorkCancellation,progress:@escaping @Sendable(Double)->Void)throws{
        let job=EngineJob(),monitor=DispatchSource.makeTimerSource(queue:.global())
        monitor.schedule(deadline:.now(),repeating:0.02);monitor.setEventHandler{do{try cancellation.check()}catch{job.cancel()}};monitor.resume();defer{monitor.cancel()}
        do{try cancellation.check();_ = try job.run(command:command,root:root,resources:resources ?? Bundle.main.resourceURL!,timeout:120,progress:progress);try cancellation.check()}
        catch EngineError.cancelled { throw CancellationError() }
        catch is CancellationError { throw CancellationError() }
        catch {
            if command == "pdf_preserve_pages" {
                let reason:String
                if case EngineError.failed(let code)=error {
                    reason="The original page content, fonts or form appearance could not be verified (\(code))."
                } else {
                    reason="The offline page verification engine is unavailable or timed out."
                }
                throw DocumentError.preservation(reason+" No destination was replaced. Keep the original, check the bundled engine or retry with fewer pages.")
            }
            if command == "pdf_preserve_annotations" {
                if let engineError = error as? EngineError, case .failed(let code) = engineError {
                    throw DocumentError.preservation("Existing annotation appearance could not be preserved (\(code)). No destination was replaced. Keep the original. Cross-page popup/reply relationships and oversized appearance resources are not supported; an unmodified copy remains available.")
                }
                throw DocumentError.preservation("The offline annotation-preservation engine is unavailable or did not finish. No destination was replaced. Keep the original and rebuild/check the bundled engine, or export an unmodified copy.")
            }
            throw failure(error)
        }
    }
    static func index(_ snapshot:URL,resources:URL?,cancellation:WorkCancellation,progress:@escaping @Sendable(Double)->Void)throws->LogicalTextIndex{
        let root=try OfficePDF.workspace();defer{try? FileManager.default.removeItem(at:root)}
        let input=root.appendingPathComponent("input.pdf");FileManager.default.createFile(atPath:input.path,contents:nil,attributes:[.posixPermissions:0o600])
        try ExportCoordinator.copyBytes(from:snapshot,to:input,cancellation:cancellation,progress:{_ in})
        try execute("pdf_text_index",root:root,resources:resources,cancellation:cancellation,progress:progress)
        let path=root.appendingPathComponent("index.json")
        guard try path.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? Int.max<=16*1024*1024 else{throw DocumentError.invalidPDF}
        let value=try JSONDecoder().decode(LogicalTextIndex.self,from:Data(contentsOf:path))
        guard value.version==1,!value.pages.isEmpty,value.pages.count<=1000 else{throw DocumentError.invalidPDF}
        for page in value.pages{guard page.runs.count<=50000,page.runs.allSatisfy({$0.matrix.count==6 && ($0.matrix+[$0.size]).allSatisfy{$0.isFinite && abs($0)<=1_000_000}}) else{throw DocumentError.invalidPDF}}
        for page in value.pages {
            for run in page.runs {
                guard run.words?.count ?? 0 <= 1000 else { throw DocumentError.invalidPDF }
                for word in run.words ?? [] {
                    let length = (run.text as NSString).length
                    guard word.start >= 0, word.start <= length, word.length > 0, word.length <= length - word.start,
                          [word.x, word.y, word.width, word.height].allSatisfy({ $0.isFinite && abs($0) <= 1_000_000 }),
                          word.width > 0, word.height > 0 else { throw DocumentError.invalidPDF }
                }
            }
        }
        return value
    }
    static func preserve(_ request:ExportRequest,native:URL,cancellation:WorkCancellation,progress:@escaping @Sendable(Double)->Void,annotationsOnly:Bool=false,changedDrawings:[Int]?=nil)throws{
        let root=try OfficePDF.workspace();defer{try? FileManager.default.removeItem(at:root)}
        var inputs:[URL]=[],mapping:[[String:Int]]=[]
        for page in request.pages{
            let url:URL
            if let id=page.effectiveSourceID{guard let source=request.sources[id] else{throw DocumentError.invalidCommand};url=source.snapshot}else{url=request.snapshot}
            let number:Int
            if let at=inputs.firstIndex(of:url){number=at}else{number=inputs.count;inputs.append(url)}
            mapping.append(["source":number,"index":page.sourceIndex])
        }
        guard inputs.count<=20 else {
            throw DocumentError.preservation("This export uses more than 20 separate PDF sources. Save smaller groups first. No destination was replaced.")
        }
        for (i,url) in ([native]+inputs).enumerated(){
            let target=root.appendingPathComponent(i==0 ? "native.pdf":"input-\(i-1).pdf")
            FileManager.default.createFile(atPath:target.path,contents:nil,attributes:[.posixPermissions:0o600])
            try ExportCoordinator.copyBytes(from:url,to:target,cancellation:cancellation,progress:{_ in})
        }
        var plan:[String:Any]=["version":1,"sources":inputs.count,"pages":mapping]
        if let changedDrawings {
            plan["changedDrawings"]=changedDrawings
            plan["primarySource"]=inputs == [request.snapshot]
        }
        try JSONSerialization.data(withJSONObject:plan).write(to:root.appendingPathComponent("plan.json"))
        if changedDrawings != nil {
            try execute("pdf_preserve_pages",root:root,resources:request.engineResources,cancellation:cancellation,progress:progress)
        } else if annotationsOnly {
            try execute("pdf_preserve_annotations",root:root,resources:request.engineResources,cancellation:cancellation,progress:progress)
        } else {
            try execute("pdf_preserve_export",root:root,resources:request.engineResources,cancellation:cancellation,progress:progress)
        }
        let handle=try FileHandle(forWritingTo:native);try handle.truncate(atOffset:0);try handle.close()
        try ExportCoordinator.copyBytes(from:root.appendingPathComponent("output.pdf"),to:native,cancellation:cancellation,progress:{_ in})
    }
    static func matches(_ index:LogicalTextIndex,pages:[PageState],query:String,sourceID:UUID?=nil,cancellation:WorkCancellation, editedOnly: Bool = false)throws->[LogicalTextMatch]{
        var found:[LogicalTextMatch]=[]
        for (position,state) in pages.enumerated() where state.effectiveSourceID==sourceID && index.pages.indices.contains(state.sourceIndex){
            try cancellation.check();let page=index.pages[state.sourceIndex],ns=page.text as NSString
            var start=0
            while start<ns.length && found.count<1000{
                let range=ns.range(of:query,options:[.caseInsensitive],range:NSRange(location:start,length:ns.length-start));if range.location==NSNotFound{break};start=range.location+max(1,range.length)
                var offset=0,boxes:[PageRectangle]=[]
                for (i,run) in page.runs.enumerated(){
                    let length=(run.text as NSString).length;defer{offset+=length}
                    guard NSIntersectionRange(range,NSRange(location:offset,length:length)).length>0,!run.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else{continue}
                    if let words = run.words {
                        for word in words where NSIntersectionRange(range, NSRange(location: offset + word.start, length: word.length)).length > 0 {
                            let rect = (state.crop ?? state.originalCrop).map { word.rect.intersection($0.rect) } ?? word.rect
                            if !rect.isNull && rect.width > 0 && rect.height > 0 { boxes.append(PageRectangle(rect)) }
                        }
                        continue
                    }
                    if editedOnly { continue }
                    let m=run.matrix,scale=hypot(m[0],m[1]),height=max(1,abs(run.size)*hypot(m[2],m[3]))
                    var width=max(1,abs(run.size)*scale*Double(max(1,run.text.count))*0.65)
                    if i+1<page.runs.count{let next=page.runs[i+1].matrix,dx=next[4]-m[4],dy=next[5]-m[5],along=scale>0 ? (dx*m[0]+dy*m[1])/scale:0
                        if along>0 && abs(dx*m[1]-dy*m[0])<max(1,height*0.05)*max(1,scale){width=along}}
                    let angle=atan2(m[1],m[0]),c=cos(angle),s=sin(angle)
                    let points=[CGPoint(x:0,y:-height*0.25),CGPoint(x:width,y:-height*0.25),CGPoint(x:0,y:height),CGPoint(x:width,y:height)].map{CGPoint(x:m[4]+$0.x*c-$0.y*s,y:m[5]+$0.x*s+$0.y*c)}
                    let minX=points.map(\.x).min()!,minY=points.map(\.y).min()!,maxX=points.map(\.x).max()!,maxY=points.map(\.y).max()!
                    let box=CGRect(x:minX,y:minY,width:maxX-minX,height:maxY-minY)
                    if let crop=state.crop ?? state.originalCrop{let clipped=box.intersection(crop.rect);if !clipped.isNull && clipped.width>0 && clipped.height>0{boxes.append(PageRectangle(clipped))}}else{boxes.append(PageRectangle(box))}
                }
                if !boxes.isEmpty{found.append(LogicalTextMatch(position:position,boxes:boxes))}
            }
        }
        return found
    }
}
