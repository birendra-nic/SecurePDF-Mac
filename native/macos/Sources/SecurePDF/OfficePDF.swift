import AppKit
import PDFKit

struct OfficeCapability:Sendable {
    let provider:URL?
    let version:String
    let available:Bool
    let message:String
}
struct OfficeConversionResult:Sendable {
    let pageCount:Int
    let format:String
    let fontNames:[String]
    let availableFonts:[String]
    let missingFonts:[String]
    let features:[String]
}

enum OfficePDF {
    static let formats=["docx","xlsx","pptx"]
    // No ambient PATH lookup, arbitrary executable picker or executable downloads.
    static func candidates(bundle:Bundle = .main, resources: URL? = nil)->[URL]{
        let resourceURL = resources ?? bundle.resourceURL
        let contents = resourceURL?.deletingLastPathComponent() ?? bundle.bundleURL.appendingPathComponent("Contents")
        let bundled = contents.appendingPathComponent("Helpers/LibreOffice.app/Contents/MacOS/soffice")
        if let resourceURL, let data = try? Data(contentsOf: resourceURL.appendingPathComponent("DevelopmentRuntime.json")),
           let config = try? JSONDecoder().decode([String: String].self, from: data),
           config["bundledOffice"] == "true" {
            return [bundled]
        }
        return [contents.appendingPathComponent("Helpers/LibreOffice.app"),
         URL(fileURLWithPath:"/Applications/LibreOffice.app"),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/LibreOffice.app")]
        .map{$0.appendingPathComponent("Contents/MacOS/soffice")}
    }
    // LibreOffice's private AF_UNIX instance socket must fit macOS sun_path.
    static func workspace()throws->URL{
        let root=URL(fileURLWithPath:"/private/tmp/SPO-"+UUID().uuidString.prefix(12))
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        return root
    }
    static let queue=DispatchSemaphore(value:1)
    static func error(_ code:String)->Error {
        let messages:[String:String]=[
            "OFFICE_ENGINE_UNAVAILABLE":"LibreOffice is unavailable. Install the official macOS LibreOffice app in Applications, then Refresh Provider. Nothing is downloaded by SecurePDF.",
            "OFFICE_ISOLATION_UNAVAILABLE":"The offline isolation service could not start. Keep the original and check this macOS installation; conversion is disabled rather than run without protection.",
            "OFFICE_ENGINE_FAILED":"LibreOffice could not render this file in the isolated offline process. Open and repair a copy in an Office editor, then try again. No destination was replaced.",
            "OFFICE_NO_OUTPUT":"LibreOffice produced no usable PDF. The file may be encrypted, damaged or unsupported. Save an unlocked DOCX/XLSX/PPTX copy and try again.",
            "OFFICE_INPUT_LIMIT":"Office input exceeds 50 MiB. Use a smaller file.",
            "OFFICE_ARCHIVE_LIMIT":"The Office package exceeds safe archive limits (4,096 entries / 200 MiB unpacked / 300:1 compression / 32 MiB per entry). Save a smaller copy.",
            "OFFICE_XML_LIMIT":"The Office file has excessive XML content. Save a smaller copy.",
            "OFFICE_ENCRYPTED_OR_LEGACY":"Encrypted or legacy Office files are unsupported. Save an unlocked DOCX, XLSX or PPTX copy first.",
            "OFFICE_INVALID_PACKAGE":"This is not a readable Office Open XML package. Repair or save a new Office copy.",
            "OFFICE_FORMAT_MISMATCH":"The file extension does not match its Office content. Choose a genuine DOCX, XLSX or PPTX file.",
            "OFFICE_INVALID_RELATIONSHIP":"The Office package has missing or invalid internal resources. Repair and save a copy first.",
            "OFFICE_ARCHIVE_PATH":"The Office package contains unsafe or ambiguous resource paths. Save a fresh copy from a trusted Office editor.",
            "OFFICE_XML_UNSAFE":"External entities or document type declarations are unsupported. Save a standard Office Open XML file.",
            "OFFICE_TIMEOUT":"Conversion exceeded its time limit and was terminated. Try a smaller document; the previous destination is unchanged.",
            "JOB_TIMEOUT":"The Office job exceeded its time limit and was terminated. Try a smaller document."]
        return DocumentError.preservation(messages[code] ?? "Office conversion could not complete (\(code)). Source and destination are protected.")
    }
    static func execute(_ command:String,root:URL,provider:URL,job:EngineJob,resources:URL,timeout:Double,progress:@escaping @Sendable(Double)->Void)throws->EngineResult{
        do{
            let data=try job.run(command:command,root:root,resources:resources,timeout:timeout,officeProvider:provider,progress:progress)
            guard let result=try JSONDecoder().decode(EngineResponse.self,from:data).result else{throw error("OFFICE_ENGINE_FAILED")};return result
        }catch EngineError.cancelled{throw CancellationError()}
        catch EngineError.failed(let code){throw error(code)}
    }
    static func capability(resources:URL=Bundle.main.resourceURL!,candidates:[URL]?=nil,job:EngineJob=EngineJob())->OfficeCapability{
        let provider=(candidates ?? self.candidates(resources: resources)).first{FileManager.default.isExecutableFile(atPath:$0.path)}
        guard let provider else{return OfficeCapability(provider:nil,version:"",available:false,message:error("OFFICE_ENGINE_UNAVAILABLE").localizedDescription)}
        do{
            let root=try workspace();defer{try? FileManager.default.removeItem(at:root)}
            let r=try execute("office_capabilities",root:root,provider:provider,job:job,resources:resources,timeout:20,progress:{_ in})
            guard r.available==true,r.networkDenied==true,Set(r.formats ?? [])==Set(formats) else{throw error("OFFICE_ENGINE_FAILED")}
            return OfficeCapability(provider:provider,version:r.version ?? "LibreOffice",available:true,message:"Ready · DOCX, XLSX, PPTX · isolated, network blocked")
        }catch{return OfficeCapability(provider:provider,version:"",available:false,message:error.localizedDescription)}
    }
    static func convert(_ source:URL,to destination:URL,provider:URL,resources:URL=Bundle.main.resourceURL!,protecting:[ProtectedSource]=[],cancellation:WorkCancellation,job:EngineJob,progress:@escaping @Sendable(Double)->Void,beforeCommit:(()throws->Void)?=nil)throws->OfficeConversionResult{
        while queue.wait(timeout:.now()+0.05) != .success{try cancellation.check()}
        defer{queue.signal()};try cancellation.check()
        let monitor=DispatchSource.makeTimerSource(queue:.global())
        monitor.schedule(deadline:.now(),repeating:0.05)
        monitor.setEventHandler{do{try cancellation.check()}catch{job.cancel()}}
        monitor.resume();defer{monitor.cancel()}
        guard formats.contains(source.pathExtension.lowercased()) else{throw error("OFFICE_FORMAT_MISMATCH")}
        let access=source.startAccessingSecurityScopedResource();defer{if access{source.stopAccessingSecurityScopedResource()}}
        let original=try ProtectedSource(url:source)
        guard let bytes=try source.resourceValues(forKeys:[.fileSizeKey]).fileSize,bytes>0,bytes<=50*1024*1024 else{throw error("OFFICE_INPUT_LIMIT")}
        let root=try workspace();defer{try? FileManager.default.removeItem(at:root)}
        let input=root.appendingPathComponent("input."+source.pathExtension.lowercased())
        FileManager.default.createFile(atPath:input.path,contents:nil,attributes:[.posixPermissions:0o600])
        try ExportCoordinator.copyBytes(from:source,to:input,cancellation:cancellation,progress:{progress($0*0.1)})
        guard try input.resourceValues(forKeys:[.fileSizeKey]).fileSize==bytes,try ProtectedSource(url:source).identity==original.identity else{throw DocumentError.destinationChanged}
        try FileManager.default.setAttributes([.posixPermissions:0o400],ofItemAtPath:input.path)
        let inspection=try execute("office_inspect",root:root,provider:provider,job:job,resources:resources,timeout:30,progress:{_ in})
        progress(0.12)
        let fonts=try OfficeFonts.stage(inspection.fontNames ?? [],in:root,cancellation:cancellation)
        progress(0.18)
        var result:OfficeConversionResult?
        // Destination checks precede expensive engine work; commit only after reopen.
        try AtomicOutput.write(to:destination,source:original,protectedCopies:protecting+fonts.protected,cancellation:cancellation,prepare:{stage in
            try cancellation.check()
            let response=try execute("office_convert",root:root,provider:provider,job:job,resources:resources,timeout:195,progress:{progress(0.1+$0*0.8)})
            try cancellation.check()
            let output=root.appendingPathComponent("out/input.pdf")
            guard let pdf=PDFDocument(url:output),!pdf.isLocked,!pdf.isEncrypted,pdf.pageCount>0,pdf.pageCount<=1000 else{throw DocumentError.invalidPDF}
            for i in 0..<pdf.pageCount {
                try cancellation.check()
                try autoreleasepool{
                    guard let page=pdf.page(at:i) else{throw DocumentError.invalidPDF}
                    let b=page.bounds(for:.mediaBox)
                    guard b.width.isFinite,b.height.isFinite,b.width>0,b.height>0,b.width<=14400,b.height<=14400 else{throw DocumentError.invalidPDF}
                    _=page.thumbnail(of:CGSize(width:128,height:128),for:.mediaBox)
                }
                progress(0.8+Double(i+1)/Double(pdf.pageCount)*0.12)
            }
            try ExportCoordinator.copyBytes(from:output,to:stage,cancellation:cancellation,progress:{progress(0.92+$0*0.08)})
            guard PDFDocument(url:stage)?.pageCount==pdf.pageCount else{throw DocumentError.invalidPDF}
            result=OfficeConversionResult(pageCount:pdf.pageCount,format:response.format ?? source.pathExtension.uppercased(),fontNames:response.fontNames ?? [],availableFonts:fonts.available,missingFonts:fonts.missing,features:response.features ?? [])
        },beforeCommit:beforeCommit)
        guard let result else{throw DocumentError.invalidPDF};progress(1);return result
    }
}
