import AppKit
import UniformTypeIdentifiers

// Explicit policy prevents folder-picker settings and cached type detection
// from disabling an ordinary .pdf in a later Open panel. PDF parsing/limits
// remain in the background loader, never in a file-picker delegate.
@MainActor final class PDFChooserPolicy: NSObject, NSOpenSavePanelDelegate {
    static let shared = PDFChooserPolicy()
    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        if url.isFileURL && (url.hasDirectoryPath || url.pathExtension.lowercased()=="pdf") {return true}
        if (try? url.resourceValues(forKeys:[.isDirectoryKey]).isDirectory) == true { return true }
        return false
    }
}
@MainActor enum NativePanels {
    static func pdfAssemblyOpen() -> NSOpenPanel {
        let panel=pdfOpen()
        // Content-type detection can disable an encrypted .pdf before the loader
        // can explain the limitation. Keep the PDF-extension delegate filter and
        // let the background loader validate bytes/encryption with a clear error.
        // An empty type list can leave AppKit's Add button disabled after a
        // restored/multiple selection on this OS. Data includes encrypted PDFs;
        // the delegate still restricts selectable files to the .pdf extension.
        panel.allowedContentTypes=[.data];panel.allowsOtherFileTypes=true
        return panel
    }
    static func pdfOpen(multiple:Bool=false) -> NSOpenPanel {
        let panel=NSOpenPanel()
        panel.title="Open PDF"; panel.prompt="Open PDF"
        panel.canChooseDirectories=false; panel.canChooseFiles=true; panel.allowsMultipleSelection=multiple
        panel.resolvesAliases=true; panel.treatsFilePackagesAsDirectories=false; panel.canCreateDirectories=false
        if multiple {
            // Document Open uses the system PDF filter alone. Combining a
            // general data type with a delegate can leave a selected PDF
            // unconfirmed in a restored multi-selection panel.
            panel.allowedContentTypes=[.pdf]
            panel.allowsOtherFileTypes=false
            return panel
        }
        // AppKit can display a valid PDF yet keep Open disabled when its
        // cached content-type binding disagrees with the selected URL. Use the
        // same proven filename admission as assembly; background PDF parsing
        // and byte limits remain mandatory. Non-PDF extensions stay disabled.
        panel.allowedContentTypes=[.data]; panel.allowsOtherFileTypes=true
        panel.delegate=PDFChooserPolicy.shared
        return panel
    }
}
