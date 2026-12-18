import Foundation

struct TextEditingEngineCapabilities: Codable, Equatable, Sendable {
    let provider: String
    let version: String
    let features: [String]
    let pageRotations: [Int]
    let targetVerificationRequired: Bool
    var compatible: Bool {
        provider == "pypdf" && !version.isEmpty && version.utf8.count <= 40 && features.count <= 16
        && Set(["direct-text", "positioned-text", "target-ownership", "glyph-fit-validation", "stored-quarter-turns"]).isSubset(of: Set(features))
        && Set(pageRotations) == Set([0,90,180,270]) && targetVerificationRequired
    }
}
enum TextEngineState: Equatable {
    case unchecked, checking
    case ready(TextEditingEngineCapabilities)
    case unavailable(OperationGuidance)
    var label: String {
        switch self {
        case .unchecked: return "Local engine not checked"
        case .checking: return "Checking the bundled local engine…"
        case .ready(let value): return "Local engine ready · \(value.provider) \(value.version)"
        case .unavailable: return "Local engine unavailable or incompatible"
        }
    }
}
struct TextEditingCapability: Equatable {
    let canStart: Bool
    let title: String
    let explanation: String
    let issue: OperationGuidance?
    static func evaluate(open:Bool, blocked:Bool, protected:Bool, retainedSources:Int, engine:TextEngineState) -> Self {
        if !open { return Self(canStart:false,title:"Open a PDF first",explanation:"Open a document, then choose a text target. Engine readiness does not prove that every PDF is editable.",issue:nil) }
        if protected {
            let issue=TextEditingGuidance.issue("TEXT_DOCUMENT_PROTECTED")
            return Self(canStart:false,title:issue.title,explanation:issue.nextStep,issue:issue)
        }
        if retainedSources >= 19 {
            let issue=TextEditingGuidance.issue("TEXT_SOURCE_LIMIT")
            return Self(canStart:false,title:issue.title,explanation:issue.nextStep,issue:issue)
        }
        if blocked { return Self(canStart:false,title:"Finish the current interaction",explanation:"Close or cancel the current job/dialog before selecting another text target.",issue:nil) }
        switch engine {
        case .checking: return Self(canStart:false,title:"Checking local engine",explanation:"Wait for the local capability check or cancel it in Text Editing Support.",issue:nil)
        case .unavailable(let issue): return Self(canStart:false,title:issue.title,explanation:issue.nextStep,issue:issue)
        case .unchecked, .ready:
            return Self(canStart:true,title:"Choose a text target to check",explanation:"Click one word/run. Ownership, font glyphs and clear space are checked for that target; an open PDF or ready engine is not an editability guarantee.",issue:nil)
        }
    }
}
enum TextEditingCapabilityWorker {
    static func check(resources:URL?, cancellation:WorkCancellation) throws -> TextEditingEngineCapabilities {
        let root=try SecureFileAccess.workspace();defer { try? FileManager.default.removeItem(at:root) }
        guard let pointer = realpath(root.path, nil) else { throw DocumentError.io("Resolving private capability workspace") }
        defer { free(pointer) }
        let canonical = URL(fileURLWithPath:String(cString:pointer),isDirectory:true)
        let job=EngineJob(),monitor=DispatchSource.makeTimerSource(queue:.global())
        monitor.schedule(deadline:.now(),repeating:.milliseconds(25))
        monitor.setEventHandler { if (try? cancellation.check()) == nil { job.cancel() } }
        monitor.resume();defer { monitor.cancel() }
        do {
            try cancellation.check()
            let data=try job.run(command:"pdf_text_capabilities",root:canonical,resources:resources ?? Bundle.main.resourceURL ?? root,timeout:10,progress:{_ in})
            try cancellation.check()
            let response=try JSONDecoder().decode(EngineResponse.self,from:data)
            guard let value=response.result?.textEditingCapabilities,value.compatible else { throw EngineError.failed("CAPABILITY_MISMATCH") }
            return value
        } catch EngineError.cancelled { throw CancellationError() }
        catch is CancellationError { throw CancellationError() }
        catch { throw TextEditingGuidance.error(error) }
    }
}
