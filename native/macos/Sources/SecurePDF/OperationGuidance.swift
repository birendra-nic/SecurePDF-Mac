import Foundation

/// Presentation data, never a log payload. Diagnostic copies contain only a
/// stable code/category; document names, paths, passwords and text are omitted.
struct OperationGuidance: Error, LocalizedError, Equatable, Sendable {
    enum Recovery: String, Sendable { case chooseTarget, editReplacement, chooseFont, checkEngine, support, destination, saveReopen }
    let code: String
    let title: String
    let reason: String
    let nextStep: String
    let recovery: Recovery
    var errorDescription: String? { reason + " " + nextStep }
    var diagnosticSummary: String { "SecurePDF\nCode: \(Self.safeCode(code))\nRecovery: \(recovery.rawValue)\nIPC protocol: 1" }
    static func safeCode(_ code: String) -> String {
        guard !code.isEmpty, code.utf8.count <= 80, code.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || $0 == 95 }) else { return "UNRECOGNIZED_ERROR" }
        return code
    }
    static func operation(_ error: Error) -> Self {
        if let issue = error as? Self { return issue }
        if let error = error as? DocumentError {
            switch error {
            case .sourceOverwrite:
                return Self(code:"SOURCE_PROTECTED",title:"Choose another destination",reason:"The destination is the original or one of its aliases.",nextStep:"Use Save As with a new file name or folder. The original, including hardlink aliases, stays protected.",recovery:.destination)
            case .symlinkDestination:
                return Self(code:"SYMLINK_DESTINATION",title:"Choose a regular destination file",reason:"The destination is a symbolic link.",nextStep:"Choose a new file name or a regular file in a writable folder.",recovery:.destination)
            case .destinationChanged:
                return Self(code:"STATE_CHANGED",title:"The document or destination changed",reason:"The operation's saved state is no longer current.",nextStep:"Select the current pages or destination again, then retry. A stale operation will not be applied.",recovery:.support)
            case .invalidCommand:
                return Self(code:"SELECTION_UNAVAILABLE",title:"Choose the pages again",reason:"The previous selection or command is no longer available.",nextStep:"Finish the current dialog, then select valid pages and retry.",recovery:.support)
            case .invalidPDF:
                return Self(code:"PDF_INPUT_LIMIT",title:"This PDF could not be opened safely",reason:error.localizedDescription,nextStep:"Check that the PDF is readable and unlocked, within the supported size/page limits, or try a smaller copy.",recovery:.support)
            case .preservation(let reason):
                return Self(code:"PRESERVATION_CHECK",title:"PDF preservation check stopped the operation",reason:reason,nextStep:"Follow the specific preservation reason above. A smaller selection does not fix every unsupported structure; keep the original and review the supported policy.",recovery:.support)
            case .io:
                return Self(code:"FILE_IO",title:"The file operation did not finish",reason:error.localizedDescription,nextStep:"Check free disk space and folder permissions, then choose a writable destination.",recovery:.destination)
            }
        }
        if let error = error as? EngineError {
            switch error {
            case .unavailable: return Self(code:"ENGINE_UNAVAILABLE",title:"The local processing engine is unavailable",reason:"This operation needs a matching bundled local worker.",nextStep:"Reopen SecurePDF or install/rebuild a complete app bundle. Check provider availability in the relevant tool; no engine is downloaded automatically.",recovery:.support)
            case .failed(let code):
                return Self(code:safeCode(code),title:"Local processing did not finish",reason:"The local worker could not return a verified result.",nextStep:"Keep the source. Retry once; if it repeats, check the installed local engine and use the diagnostic code when reporting the issue.",recovery:.support)
            case .cancelled: break
            }
        }
        return Self(code:"OPERATION_FAILED",title:"The operation did not finish",reason:error.localizedDescription,nextStep:"Keep the original and retry with a current selection or a writable destination. Review the operation's supported limits if the problem repeats.",recovery:.support)
    }
    static func legacy(_ message: String) -> Self {
        Self(code:"OPERATION_MESSAGE",title:"Review the operation's requirements",reason:message,nextStep:"Follow the specific reason above. Keep the original; unsupported cases are not silently converted or flattened.",recovery:.support)
    }
}

enum TextEditingGuidance {
    static func issue(_ rawCode: String) -> OperationGuidance {
        let code = OperationGuidance.safeCode(rawCode)
        func value(_ title:String,_ reason:String,_ next:String,_ action:OperationGuidance.Recovery) -> OperationGuidance {
            OperationGuidance(code:code,title:title,reason:reason,nextStep:next,recovery:action)
        }
        switch code {
        case "TEXT_EDIT_TARGET": return value("Choose a supported text run","This click or selection could not be matched to one uniquely owned text target.","Click directly on one word or select one horizontal line. Overlapping or multi-line targets may need another run.",.chooseTarget)
        case "TEXT_EDIT_MIXED_SELECTION": return value("Select one style run","This selection crosses styles or neighboring text runs.","Click the specific word/run to retain its own font and colour.",.chooseTarget)
        case "TEXT_EDIT_NO_TEXT": return value("No editable text object found","This page has no supported PDF text operators. It may be a scan or outlined artwork.","Choose another text page. OCR can make scans searchable; it does not make the original image text directly editable.",.chooseTarget)
        case "TEXT_EDIT_SHARED", "TEXT_EDIT_STREAM": return value("Shared page content is not editable yet","This page uses a shared stream or a stream array that this text provider cannot safely rewrite.","Choose a page with independently owned supported text. A smaller selection does not change stream ownership.",.chooseTarget)
        case "TEXT_EDIT_FORM", "TEXT_EDIT_COMPLEX": return value("This text structure is not supported yet","The target uses nested Form content or positioning/marked-content operators outside the verified editing subset.","Try another independently owned text run or page. The app will not cover, flatten or rasterize the target as a fallback.",.chooseTarget)
        case "TEXT_EDIT_ENCODING": return value("The PDF font mapping is not verified","The selected font has no verified Unicode, glyph-code and width mapping for this target.","Choose another run. A font choice can help missing replacement glyphs only after a target has been identified.",.chooseTarget)
        case "TEXT_EDIT_GLYPH", "TEXT_EDIT_RECIPE": return value("A replacement glyph is missing","The embedded PDF font cannot represent every character in your replacement.","For a positioned target, choose an installed font and preview again. Keep the original font if its available glyphs are sufficient.",.chooseFont)
        case "TEXT_EDIT_SHAPING": return value("The shaped text could not be verified","Font glyph positions or the generated font fragment did not pass validation.","Choose another installed font or shorten the replacement, then inspect the new preview. Apply remains unavailable until it verifies.",.chooseFont)
        case "TEXT_EDIT_OVERFLOW": return value("The replacement does not fit","The replacement exceeds the verified clear space on this line.","Shorten the text. If offered, Keep centered can use verified space on both sides. Text will not be silently shrunk or wrapped.",.editReplacement)
        case "TEXT_EDIT_TRANSFORM": return value("This text transform is not supported yet","The target uses a skewed/rotated text matrix or a nonunit PDF UserUnit.","Choose a supported horizontal text run. Standard stored page rotation of 90°, 180° or 270° is supported; it is different from a rotated text operator.",.chooseTarget)
        case "TEXT_EDIT_PAGE_ROTATION": return value("The PDF page rotation is invalid","The stored rotation is not an integer multiple of 90 degrees.","Use a correctly authored PDF copy with a standard page rotation. The source has not been rewritten.",.support)
        case "TEXT_EDIT_PROTECTED", "TEXT_DOCUMENT_PROTECTED": return value("This document cannot use text replacement","Protected, signed, form-bearing or tagged documents are outside the current text provider's preservation contract.","Keep the original and use supported viewing/export workflows. This check does not offer removal of protection or flattening as a workaround.",.support)
        case "TEXT_EDIT_SPACE": return value("Clear space could not be verified","Clipping or neighboring graphics prevent a safe fit calculation for this run.","Choose another run. Visually empty space alone does not prove that PDF content can be changed safely.",.chooseTarget)
        case "TEXT_EDIT_STALE", "TEXT_TARGET_STALE": return value("Choose this text target again","The document revision, page content or target changed after the preview was prepared.","Close the old preview and choose the current target. No stale replacement will be applied.",.chooseTarget)
        case "TEXT_SOURCE_LIMIT": return value("Text-edit history has reached its limit","This window retains the maximum source/content versions or input-byte budget.","Save As, review the exported copy and reopen it to begin fresh history. Your current edits are retained.",.saveReopen)
        case "PDF_OPERATOR_LIMIT", "PDF_STREAM_LIMIT", "PDF_INPUT_LIMIT", "PDF_TEXT_LIMIT", "FRAME_LIMIT": return value("This PDF exceeds an editing limit","The PDF, decoded streams or page operators exceed the worker's bounded input limits.","Choose a smaller PDF or a simpler page. Reducing only the text selection may not reduce whole-page complexity.",.chooseTarget)
        case "ENGINE_UNAVAILABLE", "COMMAND_UNSUPPORTED", "PROTOCOL_MISMATCH", "CAPABILITY_MISMATCH", "PATH_REJECTED", "INVALID_REQUEST": return value("The local text engine is not ready","The installed worker is missing, incompatible or unavailable.","Run Check Local Engine in Text Editing Support. Reopen the app or install/rebuild a complete matching app bundle if it remains unavailable. Nothing is downloaded automatically.",.checkEngine)
        case "JOB_TIMEOUT", "WORKER_EXITED": return value("The local text check did not finish","The worker stopped or reached its execution deadline.","Retry once or choose a simpler PDF. If it repeats, check the local engine and report the diagnostic code.",.checkEngine)
        case "TEXT_EDIT_VERIFY", "PDF_CONTENT_CHANGED", "INVALID_RESPONSE", "PDF_COMPATIBILITY_FAILED": return value("The replacement could not be verified","The worker output did not satisfy the content/geometry verification contract.","Keep the original and do not rely on this candidate. Choose another target or report the diagnostic code; validation will not be bypassed.",.chooseTarget)
        default: return value("This text target could not be verified","The local text worker returned a result outside the supported contract.","Choose another target or check the local engine. Include the diagnostic code when reporting a repeatable failure.",.support)
        }
    }
    static func error(_ error:Error) -> OperationGuidance {
        if let issue=error as? OperationGuidance { return issue }
        if let document = error as? DocumentError {
            switch document { case .destinationChanged, .invalidCommand: return issue("TEXT_TARGET_STALE"); default: break }
        }
        if let engine=error as? EngineError {
            switch engine { case .unavailable:return issue("ENGINE_UNAVAILABLE");case .failed(let code):return issue(code);case .cancelled:break }
        }
        return OperationGuidance.operation(error)
    }
}
