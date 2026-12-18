import SwiftUI
import PDFKit
import Darwin

struct ExistingTextTarget: Codable, Equatable, Sendable {
    let page: Int
    let object: Int
    let generation: Int
    let `operator`: Int
    let font: String
    let text: String
    let x: Double
    let baseline: Double
    let width: Double
    let size: Double
    let mode: String?
    let fontName: String?
    let endOperator: Int?
    let fingerprint: String?
    let availableWidth: Double?
    let scaled: Bool?
    let centeredBounds: [Double]?
    let runBounds: [Double]?
    let pageRotation: Int?

    var centeredRange: ClosedRange<Double>? {
        guard let bounds = centeredBounds, bounds.count == 2,
              bounds[0].isFinite, bounds[1].isFinite, bounds[0] < bounds[1] else { return nil }
        return bounds[0]...bounds[1]
    }

    func horizontalRange(centered: Bool) -> ClosedRange<Double> {
        if centered, let centeredRange { return centeredRange }
        return x...(x + (availableWidth ?? width))
    }

    var displayFontName: String {
        guard let fontName else { return "Courier" }
        let parts = fontName.split(separator: "+", maxSplits: 1)
        return parts.count == 2 && parts[0].count == 6 ? String(parts[1]) : fontName
    }

    func fitError(_ replacement: String) -> String? {
        if mode == "positioned" {
            guard !replacement.isEmpty, replacement.count <= 512,
                  !replacement.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                return "Enter one line of up to 512 characters."
            }
            guard replacement != text else { return "Edit the text, then Preview to verify glyphs and fit." }
            return nil
        }
        guard !replacement.isEmpty, replacement == replacement.trimmingCharacters(in: .whitespacesAndNewlines),
              replacement.utf8.allSatisfy({ (32...126).contains($0) }) else {
            return "Enter printable English/ASCII text without leading or trailing spaces."
        }
        guard replacement != text else { return "Enter different text to preview the replacement." }
        guard Double(replacement.utf8.count) * size * 0.6 <= width + 0.000_000_1 else {
            return "Replacement is too wide for the original line."
        }
        return nil
    }
    func fitGuidance(_ replacement: String) -> OperationGuidance? {
        guard let reason = fitError(replacement), replacement != text else { return nil }
        if mode != "positioned", replacement.utf8.allSatisfy({ (32...126).contains($0) }),
           Double(replacement.utf8.count) * size * 0.6 > width + 0.000_000_1 {
            return TextEditingGuidance.issue("TEXT_EDIT_OVERFLOW")
        }
        return OperationGuidance(code:"REPLACEMENT_INPUT",title:"Review the replacement text",reason:reason,
            nextStep: mode == "positioned" ? "Use one line within the input limit, then preview again." : "This direct encoded target accepts printable English/ASCII. Other targets may support verified installed-font shaping; no silent font substitution is applied.",recovery:.editReplacement)
    }

}

struct ExistingTextPlan: Encodable, Sendable {
    let page: Int
    let text: String
    let bounds: [Double]
    var target: ExistingTextTarget?
    var replacement: String?
    var shaped: ShapedTextPlan?
    var centerInClearSpace: Bool?
}

struct TextInspection: @unchecked Sendable { let target: ExistingTextTarget; let document: PDFDocument }

struct ExistingTextDraft: Identifiable {
    let id = UUID()
    let documentID: UUID
    let revision: UInt64
    let pageID: UUID
    let displayPage: Int
    let source: URL
    let sourceDocument: PDFDocument
    let plan: ExistingTextPlan
    let target: ExistingTextTarget
}

struct ExistingTextPreview: @unchecked Sendable {
    let draftID: UUID
    let replacement: String
    let directory: URL
    let document: PDFDocument
    let image: NSImage
    let originalImage: NSImage
    let logicalIndex: LogicalTextIndex?
    var snapshot: URL { directory.appendingPathComponent("output.pdf") }
    func discard() { try? FileManager.default.removeItem(at: directory) }
}

enum ExistingTextWorker {
    static func run(_ plan: ExistingTextPlan, source: URL, directory: URL, resources: URL?,
                    cancellation: WorkCancellation, shapingFont: String? = nil) throws -> ExistingTextTarget {
        try cancellation.check()
        guard let path = realpath(directory.path, nil) else { throw DocumentError.io("Resolving private text workspace") }
        defer { free(path) }
        let canonical = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        let input = directory.appendingPathComponent("input.pdf")
        guard FileManager.default.createFile(atPath: input.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw DocumentError.io("Staging the text-edit source")
        }
        try ExportCoordinator.copyBytes(from: source, to: input, cancellation: cancellation, progress: { _ in })
        func execute(font: String?) throws -> Data {
            try cancellation.check()
            var prepared = plan
            if let font, let target = plan.target, let text = plan.replacement {
                guard target.mode == "positioned" else { throw DocumentError.preservation("This line cannot use an installed replacement font.") }
                prepared.shaped = try HindiTextShaper.create(text, fontName: font, size: target.size,
                                                            directory: directory, cancellation: cancellation)
            }
            try JSONEncoder().encode(prepared).write(to: directory.appendingPathComponent("plan.json"))
            let job = EngineJob()
            let monitor = DispatchSource.makeTimerSource(queue: .global())
            monitor.schedule(deadline: .now(), repeating: .milliseconds(30))
            monitor.setEventHandler { if (try? cancellation.check()) == nil { job.cancel() } }
            monitor.resume()
            defer { monitor.cancel() }
            return try job.run(command: "pdf_edit_existing_text", root: canonical,
                               resources: resources ?? Bundle.main.resourceURL ?? directory, progress: { _ in })
        }
        do {
            let response: Data
            do {
                response = try execute(font: shapingFont)
            } catch EngineError.failed(let code) where shapingFont == nil
                && (code == "TEXT_EDIT_GLYPH" || code == "TEXT_EDIT_RECIPE") {
                guard let target = plan.target, let installed = NSFont(name: target.displayFontName, size: target.size),
                      installed.fontName.caseInsensitiveCompare(target.displayFontName) == .orderedSame else {
                    throw EngineError.failed(code)
                }
                response = try execute(font: installed.fontName)
            }
            try cancellation.check()
            guard let result = try JSONDecoder().decode(EngineResponse.self, from: response).result?.textEditTarget else {
                throw DocumentError.io("Reading the text-edit result")
            }
            return result
        } catch EngineError.cancelled {
            throw CancellationError()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try cancellation.check()
            throw TextEditingGuidance.error(error)
        }

    }

    // Render only the target band, with bounded pixels. These UI images never
    // enter the PDF and do not replace text or add an annotation/appearance.
    static func detailImage(_ page: PDFPage, target: ExistingTextTarget, centered: Bool = false) throws -> NSImage {
        let horizontal = target.horizontalRange(centered: centered)
        let region = CGRect(x: horizontal.lowerBound - 5, y: target.baseline - target.size * 0.65,
                            width: horizontal.upperBound - horizontal.lowerBound + 10,
                            height: target.size * 2.0).intersection(page.bounds(for: .cropBox))
        guard !region.isEmpty, let reference = page.pageRef else { throw DocumentError.invalidPDF }
        let scale = min(4, 1400 / region.width, 320 / region.height)
        let width = max(1, Int(ceil(region.width * scale))), height = max(1, Int(ceil(region.height * scale)))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw DocumentError.invalidPDF }
        context.setFillColor(CGColor(gray: 1, alpha: 1)); context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale); context.translateBy(x: -region.minX, y: -region.minY)
        context.drawPDFPage(reference)
        guard let cg = context.makeImage() else { throw DocumentError.invalidPDF }
        return NSImage(cgImage: cg, size: NSSize(width: width, height: height))
    }

    static func preview(_ draft: ExistingTextDraft, replacement: String, source: URL, resources: URL?,
                        cancellation: WorkCancellation, shapingFont: String? = nil, centered: Bool = false) throws -> ExistingTextPreview {
        let directory = try SecureFileAccess.workspace()
        do {
            var plan = draft.plan
            plan.target = draft.target
            plan.replacement = replacement
            plan.centerInClearSpace = centered ? true : nil
            _ = try run(plan, source: source, directory: directory, resources: resources, cancellation: cancellation, shapingFont: shapingFont)
            try cancellation.check()
            let output = directory.appendingPathComponent("output.pdf")
            guard let original = PDFDocument(url: source), let edited = PDFDocument(url: output),
                  edited.pageCount == original.pageCount,
                  let page = edited.page(at: draft.plan.page) else { throw DocumentError.invalidPDF }
            for index in 0..<original.pageCount {
                try cancellation.check()
                guard let before = original.page(at: index), let after = edited.page(at: index),
                      before.rotation == after.rotation, PreservationPolicy.annotationsMatch(before, after),
                      [PDFDisplayBox.mediaBox, .cropBox, .bleedBox, .trimBox, .artBox].allSatisfy({
                          ExportValidation.sameRectangle(before.bounds(for: $0), after.bounds(for: $0))
                      }), index == draft.plan.page || before.string == after.string else {
                    throw DocumentError.preservation("Page geometry, annotations or unrelated text changed during validation.")
                }
            }
            let target = draft.target
            let horizontal = target.horizontalRange(centered: centered)
            let region = CGRect(x: horizontal.lowerBound - 2, y: target.baseline - target.size * 0.4,
                                width: horizontal.upperBound - horizontal.lowerBound + 4, height: target.size * 1.5)
            let found = edited.findString(replacement, withOptions: [.literal]).contains {
                $0.pages.count == 1 && $0.pages.first === page && region.intersects($0.bounds(for: page))
            }
            let logicalIndex = OfficeTextCompatibility.applies(edited)
                ? try OfficeTextCompatibility.index(output, resources: resources, cancellation: cancellation, progress: { _ in })
                : nil
            let indexed = logicalIndex?.pages.indices.contains(draft.plan.page) == true
                && logicalIndex?.pages[draft.plan.page].text.contains(replacement) == true
            guard found || indexed else {
                throw DocumentError.preservation("The replacement could not be found in the reopened PDF text.")
            }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("input.pdf"))
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("plan.json"))
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("shaped.pdf"))
            let image = try detailImage(page, target: target, centered: centered)
            guard let originalPage = original.page(at: draft.plan.page) else { throw DocumentError.invalidPDF }
            let originalImage = try detailImage(originalPage, target: target, centered: centered)
            try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: output.path)
            return ExistingTextPreview(draftID: draft.id, replacement: replacement, directory: directory,
                                       document: edited, image: image, originalImage: originalImage, logicalIndex: logicalIndex)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}

struct ExistingTextSheet: View {
    @ObservedObject var session: DocumentSession
    let draft: ExistingTextDraft
    @State private var replacement = ""
    @State private var centered = false
    @State private var shapingFont = ""
    @State private var installedFonts: [String] = []
    @State private var preview: ExistingTextPreview?
    @State private var task: Task<Void, Never>?
    @State private var error: OperationGuidance?
    @State private var supportShown = false
    @State private var fontPickerShown = false
    @State private var requestID = UUID()
    @State private var checking = false
    @FocusState private var replacementFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Edit Existing Text").font(.headline)
                Spacer()
                Label(draft.target.runBounds == nil ? "Verified target" : "Verified style run",
                      systemImage: "checkmark.shield").foregroundStyle(.secondary).font(.caption)
            }
            ScrollView {
            VStack(alignment: .leading, spacing: 12) {
            Text("Page \(draft.displayPage) · \(draft.target.displayFontName) · \(draft.target.size.formatted()) pt")
            if let rotation = draft.target.pageRotation, rotation != 0 {
                Text("Stored page rotation \(rotation)° · Line previews are shown upright. Page orientation is preserved.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            let horizontal = draft.target.horizontalRange(centered: centered)
            Text("Original width \(draft.target.width.formatted()) pt · Clear space \((horizontal.upperBound - horizontal.lowerBound).formatted()) pt")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            Text("Original: \(draft.target.text)").textSelection(.enabled).lineLimit(3)
            if draft.target.runBounds != nil {
                Text("Only this style run will change. The surrounding text stays in place.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if draft.target.centeredRange != nil {
                Toggle("Keep centered · Use space on both sides", isOn: $centered)
                    .help("Keep the line centered while fitting within its verified PDF boundaries")
                    .onChange(of: centered) { _ in schedule() }
            }
            if draft.target.mode == "positioned" {
                Picker("Font", selection: $shapingFont) {
                    Text("Original font (automatic)").tag("")
                    ForEach(installedFonts, id: \.self) { Text($0).tag($0) }
                }
                .help("Keep the embedded font or choose an installed font for new characters. Preview shows the selected font before Apply.")
                .onChange(of: shapingFont) { _ in fontPickerShown = false; schedule() }
            }
            TextField("Replacement", text: $replacement).textFieldStyle(.roundedBorder)
                .accessibilityLabel("Replacement text")
                .accessibilityHint("Edit one line. Glyphs and fit are checked automatically after typing.")
                .focused($replacementFocused)
                .onChange(of: replacement) { _ in schedule() }
            HStack(spacing: 8) {
                if checking { ProgressView().controlSize(.small) }
                Label(status, systemImage: checking ? "hourglass" : preview != nil ? "checkmark.circle.fill" : "info.circle")
                    .font(.callout).foregroundStyle(currentGuidance != nil ? Color.orange : preview != nil ? Color.green : Color.secondary)
            }.fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 24, alignment: .leading).accessibilityLabel(announcement)
            if let issue = currentGuidance, !checking {
                VStack(alignment: .leading, spacing: 8) {
                    Text(issue.reason).fixedSize(horizontal: false, vertical: true)
                    Text("Next step: " + issue.nextStep).font(.callout).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if issue.recovery == .chooseFont && draft.target.mode == "positioned" {
                            Button("Choose Font…") { fontPickerShown = true }
                                .popover(isPresented: $fontPickerShown) {
                                    VStack(alignment: .leading) {
                                        Text("Choose an installed font, then inspect the new preview.")
                                        Picker("Replacement Font", selection: $shapingFont) {
                                            Text("Original font (automatic)").tag("")
                                            ForEach(installedFonts, id: \.self) { Text($0).tag($0) }
                                        }
                                    }.padding().frame(width: 360)
                                }
                        } else if issue.recovery == .chooseTarget {
                            Button("Choose Another Target", action: session.chooseAnotherExistingTextTarget)
                        } else if issue.recovery == .editReplacement {
                            Button("Edit Replacement") { replacementFocused = true }
                        }
                        Button("Text Editing Support…") { supportShown = true }
                    }
                    GuidanceDetails(issue: issue)
                }.padding(10).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            }
            VStack(alignment: .leading, spacing: 8) {
                if let preview {
                    detail(preview.originalImage, title: "Original")
                    detail(preview.image, title: "Edited preview")
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "text.magnifyingglass").font(.title)
                        Text(checking ? "Checking font glyphs, clear space and saved PDF content…" : "Change the text to see a verified preview here.")
                            .font(.callout).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, minHeight: 196)
                }
            }.padding(12).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            Text(shapingFont.isEmpty ? "Size, colour and baseline stay fixed. Original font is reused when available." : "The selected font is embedded. Size, colour and baseline stay fixed.")
                .font(.caption).foregroundStyle(.secondary)
            }
            }.frame(maxHeight: 480)
            HStack {
                Button("Support…") { supportShown = true }.help("Check the local text engine and read target-specific limitations")
                if preview != nil {
                    Button("Copy Edited Text") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(replacement, forType: .string) }
                        .help("Copy the text verified in this preview")
                }
                Spacer()
                Button("Cancel") { session.existingTextDraft = nil }.keyboardShortcut(.cancelAction)
                Button(checking ? "Check Now" : "Preview") { startPreview() }
                    .disabled(draft.target.fitError(replacement) != nil).help("Check glyphs and fit now; typing also checks automatically")
                Button("Apply") {
                    guard let prepared = preview, prepared.replacement == replacement else { return }
                    do { try session.applyExistingText(draft, preview: prepared); preview = nil }
                    catch { self.error = TextEditingGuidance.error(error) }
                }.disabled(preview == nil || checking).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 660)
             .popover(isPresented: $supportShown) { TextEditingSupportView(session: session) }
             .onAppear {
                installedFonts = NSFontManager.shared.availableFonts.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                replacement = draft.target.text; replacementFocused = true
            }
            .onDisappear { clearPreview() }
            .onChange(of: announcement) { text in
                guard !checking else { return }
                NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested,
                    userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
            }
    }
    private var status: String {
        if checking { return "Checking glyphs and fit…" }
        if let issue = currentGuidance { return issue.title }
        if preview != nil { return "Fits verified space · Ready to apply" }
        return draft.target.fitError(replacement) ?? "Preview required"
    }
    private var currentGuidance: OperationGuidance? { error ?? draft.target.fitGuidance(replacement) }
    private var announcement: String {
        if let issue = currentGuidance, !checking { return issue.title + ". " + issue.reason + " " + issue.nextStep }
        return status
    }
    private func detail(_ image: NSImage, title: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity).frame(height: 72)
                .background(.white).accessibilityLabel("\(title): target line at its original baseline")
        }
    }
    private func clearPreview() {
        requestID = UUID(); task?.cancel(); task = nil; checking = false
        preview?.discard(); preview = nil; error = nil
    }
    private func schedule() {
        clearPreview()
        guard draft.target.fitError(replacement) == nil else { return }
        let epoch = requestID
        checking = true
        task = Task {
            do { try await Task.sleep(nanoseconds: 650_000_000) } catch { return }
            guard epoch == requestID, !Task.isCancelled else { return }
            await verify(epoch)
        }
    }
    private func startPreview() {
        clearPreview(); checking = true
        let epoch = requestID
        task = Task { await verify(epoch) }
    }
    @MainActor private func verify(_ epoch: UUID) async {
        let text = replacement
        do {
            let result = try await session.previewExistingText(draft, replacement: text, shapingFont: shapingFont.isEmpty ? nil : shapingFont, centered: centered)
            guard !Task.isCancelled, epoch == requestID, replacement == text else { result.discard(); return }
            preview = result; error = nil
        } catch {
            if !Task.isCancelled, epoch == requestID { self.error = TextEditingGuidance.error(error) }
        }
        if epoch == requestID { task = nil; checking = false }
    }
}
