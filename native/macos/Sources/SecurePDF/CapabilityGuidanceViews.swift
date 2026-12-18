import SwiftUI
import AppKit

struct GuidanceDetails: View {
    let issue: OperationGuidance
    var body: some View {
        DisclosureGroup("Diagnostic code") {
            Text(OperationGuidance.safeCode(issue.code)).font(.caption.monospaced()).textSelection(.enabled)
                .accessibilityLabel("Diagnostic code: \(OperationGuidance.safeCode(issue.code))")
            Button("Copy Diagnostic Code") {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(issue.diagnosticSummary,forType:.string)
            }.help("Copy the code/category only; no document text, passwords, names or file paths")
        }.font(.caption)
    }
}
struct TextEditingSupportView: View {
    @ObservedObject var session: DocumentSession
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack { Text("Text Editing Support").font(.headline); Spacer(); Label("Offline",systemImage:"lock.shield").foregroundStyle(.secondary) }
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    Text(session.textEngineState.label).font(.callout.weight(.medium)).accessibilityLabel(session.textEngineState.label)
                    if case .checking = session.textEngineState {
                        HStack { ProgressView().controlSize(.small); Button("Cancel Check",action:session.cancelTextCapabilityCheck) }
                    } else {
                        Button("Check Local Engine") { Task { await session.checkTextEditingCapabilities() } }
                            .disabled(session.busy).help("Start the bundled parser with no PDF input and verify its supported protocol/features. No network request or download.")
                    }
                    if case .ready = session.textEngineState {
                        Text("The bundled parser started successfully. This checks installation compatibility, not whether every page or text target can be edited.").font(.caption).foregroundStyle(.secondary)
                    }
                    if case .unavailable(let issue) = session.textEngineState {
                        Text(issue.reason).fixedSize(horizontal:false,vertical:true)
                        Text(issue.nextStep).font(.callout).fixedSize(horizontal:false,vertical:true)
                        GuidanceDetails(issue:issue)
                    }
                    Divider()
                    Text("Current document").font(.subheadline.weight(.semibold))
                    Text(session.textEditingSupportCapability.title)
                    Text(session.textEditingSupportCapability.explanation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                    Text("Checked after you choose a target").font(.subheadline.weight(.semibold))
                    Text("• One independently owned horizontal text run\n• Verified font encoding, replacement glyphs and clear space\n• Stored page rotation of 0°, 90°, 180° or 270°\n• Page, annotation and output preservation before Save As")
                        .font(.callout).fixedSize(horizontal:false,vertical:true)
                    Text("Supported with validation").font(.subheadline.weight(.semibold))
                    Text("Direct Tj and positioned/TJ text, mixed page/annotation history, and verified installed-font Hindi shaping. Each target and replacement must still pass its own check.")
                        .font(.callout).fixedSize(horizontal:false,vertical:true)
                    Text("Limits to keep in mind").font(.subheadline.weight(.semibold))
                    Text("Shared streams/Form content, unverified encodings, skewed text, protected/forms/tagged structure and arbitrary multiline reflow remain limited. Nonzero MediaBox-origin export is not qualified. A smaller selection does not repair every unsupported structure.")
                        .font(.callout).fixedSize(horizontal:false,vertical:true)
                    Text("Add Text places a new annotation; it does not replace original content. OCR adds searchable text to scans; it does not make the scanned image's lettering directly editable.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.frame(maxHeight:450)
            Divider()
            HStack {
                Button("Open SecurePDF Help") { HelpWindowController.shared.show() }.help("Read offline Hindi or English instructions")
                Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width:510)
    }
}
struct OperationGuidanceView: View {
    @ObservedObject var session: DocumentSession
    let issue: OperationGuidance
    @State private var supportShown=false
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Label(issue.title,systemImage:"info.circle").font(.headline)
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    Text(issue.reason).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    Text("Next step").font(.subheadline.weight(.semibold))
                    Text(issue.nextStep).fixedSize(horizontal:false,vertical:true)
                    GuidanceDetails(issue:issue)
                }.frame(maxWidth:.infinity,alignment:.leading)
            }.frame(maxHeight:300)
            Divider()
            HStack {
                if issue.recovery == .checkEngine {
                    Button("Text Editing Support…") { supportShown=true }
                        .popover(isPresented:$supportShown) { TextEditingSupportView(session:session) }
                } else { Button("SecurePDF Help") { HelpWindowController.shared.show() } }
                Spacer()
                if issue.recovery == .chooseTarget && session.document != nil {
                    Button("Choose Another Target",action:session.chooseAnotherExistingTextTarget).keyboardShortcut(.defaultAction)
                }
                Button("Back to Document",action:session.dismissOperationGuidance).keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width:520)
    }
}
