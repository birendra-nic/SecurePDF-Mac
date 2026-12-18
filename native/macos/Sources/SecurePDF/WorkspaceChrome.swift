import SwiftUI

extension WorkspaceMode {
    var symbol:String {
        switch self {case .view:return "doc.text.magnifyingglass";case .annotate:return "pencil.tip";case .organize:return "square.grid.2x2"}
    }
    var guidance:String {
        switch self {
        case .view:return "Read, find text, navigate pages and change zoom"
        case .annotate:return "Edit supported text, highlight, add notes and draw"
        case .organize:return "Select, insert, rotate, extract and arrange pages"
        }
    }
}

/// The labels remain visible at every width; icons are supplementary cues.
struct WorkspaceModeSelector:View {
    @ObservedObject var session:DocumentSession
    var compact=false
    @Environment(\.colorScheme) private var colorScheme
    var body:some View {
        HStack(spacing:2) {
            ForEach(WorkspaceMode.allCases) { mode in
                Button {session.setWorkspaceMode(mode)} label:{
                    HStack(spacing:5) {
                        if !compact {Image(systemName:mode.symbol).font(.system(size:12,weight:.medium))}
                        Text(mode.rawValue).font(.system(size:12,weight:session.workspaceMode == mode ? .semibold:.medium))
                    }.padding(.horizontal,9).frame(height:28)
                        .foregroundStyle(session.workspaceMode == mode && colorScheme != .dark ? Color.accentColor:Color.primary)
                        .background(session.workspaceMode == mode ? Color.accentColor.opacity(0.12):Color.clear,in:RoundedRectangle(cornerRadius:6))
                        .overlay(RoundedRectangle(cornerRadius:6).stroke(session.workspaceMode == mode ? Color.accentColor.opacity(0.25):Color.clear,lineWidth:1))
                        .contentShape(Rectangle())
                }.buttonStyle(.borderless)
                    .help("\(mode.rawValue): \(mode.guidance)")
                    .accessibilityLabel("\(mode.rawValue) mode")
                    .accessibilityValue(session.workspaceMode == mode ? "Selected":"")
                    .accessibilityAddTraits(session.workspaceMode == mode ? .isSelected:[])
                    .accessibilityIdentifier("workspace-mode-\(mode.rawValue.lowercased())")
                    .accessibilityHint(mode.guidance)
            }
        }.padding(3)
            .background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:9))
            .overlay(RoundedRectangle(cornerRadius:9).stroke(Color.primary.opacity(0.08)))
            .fixedSize().disabled(session.interactionBlocked)
            .accessibilityElement(children:.contain).accessibilityLabel("Workspace mode")
    }
}

struct WorkspaceActionLabel:View {
    let title:String
    let symbol:String
    var body:some View {
        HStack(spacing:6) {
            Image(systemName:symbol).font(.system(size:14,weight:.medium))
            Text(title).font(.system(size:12,weight:.medium))
        }.fixedSize()
    }
}

struct WorkspaceControlGroup<Content:View>:View {
    @ViewBuilder var content:()->Content
    var body:some View {
        HStack(spacing:8,content:content)
            .padding(.horizontal,8).frame(height:32)
            .background(Color(nsColor:.controlBackgroundColor).opacity(0.65),in:RoundedRectangle(cornerRadius:8))
            .overlay(RoundedRectangle(cornerRadius:8).stroke(Color.primary.opacity(0.07)))
    }
}

extension DocumentSession {
    var canSaveCopy:Bool {document != nil && !interactionBlocked}
}
