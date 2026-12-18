import SwiftUI
import PDFKit

struct PDFSecurityInfo:Codable,Sendable,Equatable{
    let encrypted:Bool;let owner:Bool;let user:Bool;let bits:Int;let revision:Int;let method:String;let permissions:[String:Bool]
    var restricted:Bool{encrypted && !owner && ["extract","modifyannotations","modifyassembly","modifyforms","modifyother","printhigh"].contains{permissions[$0] != true}}
    var summary:String{encrypted ? "\(method) · \(bits)-bit · \(owner ? "Owner access":restricted ? "Restricted user · read-only":"User access")":"Unencrypted"}
}
enum PDFSecurityError:Error,LocalizedError{
    case passwordRequired,wrongPassword,ownerRequired,protectionRequired,invalidPassword,unavailable,failed(String)
    var errorDescription:String?{switch self{
    case .passwordRequired:return "Encrypted PDF. Enter its password to continue."
    case .wrongPassword:return "That password did not unlock the PDF. Try the document's user or owner password."
    case .ownerRequired:return "This user password has restrictions. Open with the owner password to edit or change protection. View/search and unchanged encrypted Save As remain available."
    case .protectionRequired:return "These pages require password protection. Use protected Save As or export the selected pages as one protected PDF."
    case .invalidPassword:return "Use different, nonempty user and owner passwords, each at most 127 UTF-8 bytes, and confirm both exactly."
    case .unavailable:return "The bundled native qpdf security provider is unavailable. Rebuild the local runtime/app; no document was changed."
    case .failed(let code):return "PDF security operation could not be verified (\(code)). Keep the original; no destination was replaced."
    }}
}
struct PDFProtection:Sendable{
    var user:String;var owner:String
    var printing="full",copying=true,annotations=true,assembly=true,forms=true,changes=true
    var valid:Bool{!user.isEmpty && !owner.isEmpty && user != owner && [user,owner].allSatisfy{!$0.contains("\0") && $0.utf8.count<=127} && ["none","low","full"].contains(printing)}
    var input:[String:String]{["userPassword":user,"ownerPassword":owner,"print":printing,"extract":copying ? "y":"n","annotations":annotations ? "y":"n","assembly":assembly ? "y":"n","forms":forms ? "y":"n","changes":changes ? "y":"n"]}
}
struct PreparedSecurity:Sendable{let root:URL;let info:PDFSecurityInfo;var output:URL{root.appendingPathComponent("output.pdf")};var verified:URL{root.appendingPathComponent("verified.pdf")}}
enum PDFSecurity{
    static func available(resources:URL?=nil)->Bool{
        let resources=resources ?? Bundle.main.resourceURL ?? URL(fileURLWithPath:".")
        guard let data=try? Data(contentsOf:resources.appendingPathComponent("DevelopmentRuntime.json")),let config=try? JSONDecoder().decode([String:String].self,from:data),let path=config["qpdf"] else{return false}
        let url=path.hasPrefix("/") ? URL(fileURLWithPath:path):resources.deletingLastPathComponent().appendingPathComponent(path)
        return FileManager.default.isExecutableFile(atPath:url.path)
    }
    static func run(_ command:String,source:URL,input:[String:String],resources:URL?,cancellation:WorkCancellation,progress:@escaping @Sendable(Double)->Void)throws->PreparedSecurity{
        guard available(resources:resources) else{throw PDFSecurityError.unavailable}
        let root=URL(fileURLWithPath:"/private/tmp/SPSEC-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        do{
            let file=root.appendingPathComponent("input.pdf");FileManager.default.createFile(atPath:file.path,contents:nil,attributes:[.posixPermissions:0o600])
            try ExportCoordinator.copyBytes(from:source,to:file,cancellation:cancellation,progress:{_ in})
            let job=EngineJob(),monitor=DispatchSource.makeTimerSource(queue:.global())
            monitor.schedule(deadline:.now(),repeating:0.02);monitor.setEventHandler{if (try? cancellation.check())==nil{job.cancel()}};monitor.resume();defer{monitor.cancel()}
            let bytes:Data
            do{bytes=try job.run(command:command,root:root,resources:resources ?? Bundle.main.resourceURL ?? URL(fileURLWithPath:"."),timeout:120,sensitiveInput:input,progress:progress)}catch{
                try cancellation.check()
                if let error=error as? EngineError,case .failed(let code)=error{
                    if code=="WRONG_PASSWORD"{throw PDFSecurityError.wrongPassword}
                    if code=="SECURITY_ENGINE_UNAVAILABLE"{throw PDFSecurityError.unavailable}
                    throw PDFSecurityError.failed(code)
                };throw PDFSecurityError.failed("PROVIDER_FAILED")
            }
            try cancellation.check();let result=try JSONDecoder().decode(EngineResponse.self,from:bytes)
            guard let info=result.result?.security else{throw PDFSecurityError.failed("INVALID_RESPONSE")}
            return PreparedSecurity(root:root,info:info)
        }catch{try? FileManager.default.removeItem(at:root);throw error}
    }
    static func protectedExport(_ request:ExportRequest,to destination:URL,options:PDFProtection,cancellation:WorkCancellation,progress:@escaping @Sendable(Double)->Void,beforeCommit:(() throws -> Void)?=nil,requireNew:Bool=false)throws{
        guard options.valid else{throw PDFSecurityError.invalidPassword}
        let root=try SecureFileAccess.workspace();defer{try? FileManager.default.removeItem(at:root)}
        var plain=request;plain.source.encryptedSnapshot=nil
        let clear=root.appendingPathComponent("working.pdf")
        try ExportCoordinator.export(plain,to:clear,cancellation:cancellation,progress:{progress($0*0.4)},privateWorkingCopy:true)
        let result=try run("pdf_encrypt",source:clear,input:options.input,resources:request.engineResources,cancellation:cancellation,progress:{progress(0.4+$0*0.4)})
        defer{try? FileManager.default.removeItem(at:result.root)}
        guard let before=PDFDocument(url:clear),let after=PDFDocument(url:result.verified),before.pageCount==after.pageCount,after.pageCount==request.pages.count else{throw PDFSecurityError.failed("REOPEN_FAILED")}
        for i in 0..<before.pageCount{
            try cancellation.check()
            try autoreleasepool{
                guard let a=before.page(at:i),let b=after.page(at:i) else{throw DocumentError.invalidPDF}
                try ExportValidation.verify(a,b,rotation:a.rotation,pageNumber:i+1,cancellation:cancellation)
                guard try ExportValidation.visuallyEquivalent(a,b,cancellation:cancellation) else{throw PDFSecurityError.failed("APPEARANCE_CHANGED")}
            }
        }
        guard let locked=PDFDocument(url:result.output),locked.isEncrypted,locked.isLocked,!locked.unlock(withPassword:UUID().uuidString) else{throw PDFSecurityError.failed("LOCK_VERIFICATION_FAILED")}
        // PDFKit's password codec cannot open some valid Unicode R6 passwords.
        // qpdf has already independently authenticated user+owner and decrypted
        // the result for the complete native content/appearance check above.
        // ASCII output must ALSO unlock directly in PDFKit; Unicode uses the
        // same qpdf unlock path as normal SecurePDF encrypted input.
        let nativeUnlock=locked.unlock(withPassword:options.user)
        if options.user.unicodeScalars.allSatisfy({$0.isASCII}) && (!nativeUnlock || locked.pageCount != request.pages.count){throw PDFSecurityError.failed("NATIVE_UNLOCK_FAILED")}
        var copies=request.protectedInputs+[try ProtectedSource(url:request.snapshot)]+request.sources.values.compactMap(\.original)+(try request.sources.values.map{try ProtectedSource(url:$0.snapshot)})
        if let original=request.source.encryptedSnapshot{copies.append(try ProtectedSource(url:original))}
        try AtomicOutput.write(to:destination,source:request.source,protectedCopies:copies,cancellation:cancellation,requireNew:requireNew,prepare:{stage in
            try ExportCoordinator.copyBytes(from:result.output,to:stage,cancellation:cancellation,progress:{_ in})
        },beforeCommit:beforeCommit)
        progress(1)
    }
}

@MainActor enum PasswordDialogs{
    static func field(_ label:String)->NSSecureTextField{let f=NSSecureTextField(frame:CGRect(x:0,y:0,width:390,height:24));f.placeholderString=label;f.setAccessibilityLabel(label);return f}
    static func askPassword(window:NSWindow,owner:Bool,error:String?,assemblyName:String?=nil)async->String?{
        let alert=NSAlert();alert.messageText=assemblyName != nil ? "Unlock PDF for page assembly" : owner ? "Unlock editing":"Open encrypted PDF"
        alert.informativeText=(error.map{$0+"\n\n"} ?? "")+"Password is used only in memory and is not saved. A private unlocked working copy is created until close; the original stays encrypted."
        if let assemblyName {
            alert.informativeText = (error.map { $0 + "\n\n" } ?? "") + "Enter the owner password for \(assemblyName). SecurePDF uses a private working copy and requires password protection when saving pages from it."
        }
        let input=field(owner ? "Owner password":"PDF password");alert.accessoryView=input;alert.addButton(withTitle:"Unlock");alert.addButton(withTitle:"Cancel")
        return await withCheckedContinuation{c in alert.beginSheetModal(for:window){response in let value=input.stringValue;input.stringValue="";c.resume(returning:response == .alertFirstButtonReturn ? value:nil)}}
    }
    static func protection(window:NSWindow, confirmTitle:String = "Choose Destination…")async->PDFProtection?{
        var error:String?
        while true{
            let alert=NSAlert();alert.messageText="Protect PDF with Password"
            alert.informativeText=(error.map{$0+"\n\n"} ?? "")+"Native qpdf · AES-256. User password opens the file; owner password controls permissions. Passwords are not saved. Encryption changes invalidate digital signatures. Permissions are viewer-enforced hints, not guaranteed DRM. For Preview/other-reader compatibility, ASCII passwords are recommended; SecurePDF opens Unicode passwords through its local provider."
            let stack=NSStackView();stack.orientation = .vertical;stack.alignment = .leading;stack.spacing=8
            let user=field("Open password"),confirm=field("Confirm open password"),owner=field("Owner password"),confirmOwner=field("Confirm owner password")
            for input in [user,confirm,owner,confirmOwner]{input.widthAnchor.constraint(equalToConstant:390).isActive=true;stack.addArrangedSubview(input)}
            let printRow=NSStackView();let printing=NSPopUpButton();printing.addItems(withTitles:["Full quality","Low quality (150 dpi)","Not allowed"]);printing.setAccessibilityLabel("Printing permission");printRow.addArrangedSubview(NSTextField(labelWithString:"Printing"));printRow.addArrangedSubview(printing);stack.addArrangedSubview(printRow)
            let titles=["Allow text/image copying","Allow annotations","Allow page assembly","Allow form filling","Allow other document changes"]
            let checks=titles.map{title -> NSButton in let b=NSButton(checkboxWithTitle:title,target:nil,action:nil);b.state = .on;stack.addArrangedSubview(b);return b}
            stack.addArrangedSubview(NSTextField(wrappingLabelWithString:"Accessibility remains allowed by AES-256 policy. Restrictions may be ignored by other software."))
            stack.frame=CGRect(x:0,y:0,width:390,height:330);alert.accessoryView=stack
            alert.addButton(withTitle:confirmTitle);alert.addButton(withTitle:"Cancel")
            let response=await withCheckedContinuation{c in alert.beginSheetModal(for:window){c.resume(returning:$0)}}
            let options=PDFProtection(user:user.stringValue,owner:owner.stringValue,printing:["full","low","none"][printing.indexOfSelectedItem],copying:checks[0].state == .on,annotations:checks[1].state == .on,assembly:checks[2].state == .on,forms:checks[3].state == .on,changes:checks[4].state == .on)
            let matches=user.stringValue==confirm.stringValue && owner.stringValue==confirmOwner.stringValue
            for f in [user,confirm,owner,confirmOwner]{f.stringValue=""}
            if response != .alertFirstButtonReturn{return nil}
            if options.valid && matches{return options};error=PDFSecurityError.invalidPassword.localizedDescription
        }
    }
}
@MainActor extension DocumentSession{
    var editingBlocked:Bool{interactionBlocked || sourceSecurity?.restricted == true}
    var canPrintProtected: Bool {
        !containsProtectedImports && (sourceSecurity?.restricted != true || sourceSecurity?.permissions["printhigh"] == true)
    }
    func unlockEditing(){guard !interactionBlocked,sourceSecurity?.restricted == true,let url=sourceReference?.url else{return};Task{await openPasswordFlow(url,requireOwner:true)}}
    func openPasswordFlow(_ url:URL,requireOwner:Bool=false)async{
        guard let window=documentWindow ?? NSApp.keyWindow else{do{try await loadDocument(at:url)}catch{presentOperationError(error)};return}
        var password:String?;defer{password=nil;presentingPassword=false}
        if requireOwner{presentingPassword=true;password=await PasswordDialogs.askPassword(window:window,owner:true,error:nil);if password==nil{return}}
        while true{
            do{try await loadDocument(at:url,password:password,requireOwner:requireOwner);return}
            catch PDFSecurityError.passwordRequired{presentingPassword=true;password=await PasswordDialogs.askPassword(window:window,owner:requireOwner,error:nil)}
            catch PDFSecurityError.wrongPassword{presentingPassword=true;password=await PasswordDialogs.askPassword(window:window,owner:requireOwner,error:PDFSecurityError.wrongPassword.localizedDescription)}
            catch PDFSecurityError.ownerRequired{presentingPassword=true;password=await PasswordDialogs.askPassword(window:window,owner:true,error:PDFSecurityError.ownerRequired.localizedDescription)}
            catch{presentOperationError(error);return}
            if password==nil{message="Password entry cancelled. Current workspace unchanged.";return}
        }
    }
    func protectDocument(){guard !editingBlocked,document != nil else{return};Task{_ = await saveProtectedDocument(reviewOutput:true)}}
}
