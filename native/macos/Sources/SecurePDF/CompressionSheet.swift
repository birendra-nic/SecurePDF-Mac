import SwiftUI
import UniformTypeIdentifiers

struct CompressionSheet: View {
    @ObservedObject var session: DocumentSession
    @State private var input: CompressionInput?
    @State private var comparison: CompressionComparison?
    @State private var targetMode = false
    @State private var targetText = "500"
    @State private var targetUnit: TargetSizeUnit = .kb
    @State private var targetResult: TargetCompressionResult?
    @State private var profile: CompressionProfile = .email
    private var preset: CompressionPreset { profile.mappedPreset }
    @State private var token: WorkCancellation?
    @State private var progress = 0.0
    @State private var choosing = false
    @State private var activity = ""
    @State private var error: String?
    @State private var saved: URL?

    @State private var trialNotice: String?
    @State private var offerLossless = false

    private var working: Bool { token != nil || choosing }

    private var targetIssue: String? {
        guard targetMode else { return nil }
        do { _ = try targetUnit.bytes(targetText); return nil }
        catch { return error.localizedDescription }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Compress PDF").font(.title2.bold())
                Spacer()
                Label("Offline", systemImage: "lock.shield").foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
            Text(session.name).font(.headline).lineLimit(2)
                .help(session.name)
            if let input {
                Text("\(CompressionError.size(input.analysis.inputBytes)) · \(count(input.analysis.pageCount, "page")) · \(count(input.analysis.directImages, "page image")) · \(count(input.analysis.annotatedPages, "annotated page"))")
                    .font(.callout)
                Text(input.analysis.sampleHasText ? "Selectable text detected in the first five pages." : "No selectable text detected in the first five pages.")
                    .font(.caption).foregroundStyle(.secondary)
                if input.request.modified {
                    Text("Original PDF: \(CompressionError.size(input.originalBytes)). Savings compare against the current edits.").font(.caption).foregroundStyle(.secondary)
                }
                Picker("Compression goal", selection: $targetMode) {
                    Text("Use Profile").tag(false)
                    Text("Target File Size").tag(true)
                }.pickerStyle(.segmented).disabled(working)
                    .help("Choose a profile or search for a copy within an exact size limit")
                if targetMode {
                    HStack {
                        Text("Maximum file size")
                        TextField("500", text: $targetText)
                            .textFieldStyle(.roundedBorder).frame(width: 100)
                            .accessibilityLabel("Target size limit")
                        Picker("Unit", selection: $targetUnit) {
                            ForEach(TargetSizeUnit.allCases) { Text($0.rawValue).tag($0) }
                        }.frame(width: 90)
                    }.disabled(working)
                    Text("1 KB = 1,000 bytes · 1 MB = 1,000,000 bytes")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Starts with lossless cleanup, then tests up to seven image settings from 300 to 96 dpi and JPEG quality 90 to 60. Stops at the first verified fit. Each trial uses the original working snapshot.")
                        .font(.callout)
                    if let targetIssue {
                        Text(targetIssue).font(.caption).foregroundStyle(.red)
                    } else if let limit = try? targetUnit.bytes(targetText), limit >= input.analysis.inputBytes {
                        Label("Current PDF already fits this limit.", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                    }
                } else {
                HStack(alignment: .top, spacing: 14) {
                    VStack(alignment: .leading) {
                        Text("Profile").font(.caption).foregroundStyle(.secondary)
                        Picker("Profile", selection: Binding(
                            get: { profile },
                            set: { value in
                                profile = value
                                resetTrial()
                            }
                        )) {
                            ForEach(CompressionProfile.allCases) { Text($0.title).tag($0) }
                        }.labelsHidden().accessibilityLabel("Compression profile")
                            .help("Choose a sharing, print or preservation profile")
                    }
                    VStack(alignment: .leading) {
                        Text("Image downsampling").font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Text(profile.mappedImages.title)
                            Spacer(minLength: 8)
                            Image(systemName: "lock.fill").foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 9).padding(.vertical, 5)
                        .background(Color(nsColor: .controlBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.secondary.opacity(0.25)))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Image downsampling")
                        .accessibilityValue(profile.mappedImages.title + ", determined by profile")
                        .help("Set automatically by the selected profile")
                    }
                }.disabled(working)
                Text(profile.explanation).font(.callout)
                Text(preset.explanation).font(.callout)
                if let estimate = input.analysis.estimates[preset.rawValue], estimate > 0 {
                    Text("Estimated image savings: \(CompressionError.size(estimate)) based on image encoding and pixel reduction. Actual savings depend on the images.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    if preset != .lossless {
                        Text("No eligible image needs this compression setting. This trial will use lossless cleanup.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Run a trial to measure lossless savings.").font(.caption).foregroundStyle(.secondary)
                }
            }
            }
            if let result = targetResult, let actual = result.comparison.analysis.outputBytes {
                Label(result.meetsTarget ? "Target reached" : "Target not reached",
                      systemImage: result.meetsTarget ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(result.meetsTarget ? Color.green : Color.orange)
                Text("Limit \(result.targetBytes.formatted()) bytes · Actual \(actual.formatted()) bytes · \(result.attempts) trials")
                    .font(.callout).monospacedDigit()
                Text(result.recipe?.title ?? "Lossless cleanup")
                    .font(.caption).foregroundStyle(.secondary)
                if !result.meetsTarget {
                    Text("This is the smallest verified result found. It exceeds the limit by \((actual - result.targetBytes).formatted()) bytes. Increase the limit or save this best available copy.")
                        .font(.callout)
                }
                if result.timeLimitReached {
                    Text("The search time limit was reached. The best verified result is shown.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let comparison, let bytes = comparison.analysis.outputBytes {
                let before = comparison.analysis.inputBytes
                let percent = Double(before - bytes) / Double(before)
                Text("\(CompressionError.size(before)) → \(CompressionError.size(bytes)) · \(percent.formatted(.percent.precision(.fractionLength(1)))) smaller")
                    .font(.headline)
                Text("Page \(comparison.page) preview · \(count(comparison.analysis.changedImages, "image")) optimized · \(count(comparison.analysis.pageCount, "page")) verified")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(alignment: .top, spacing: 18) {
                    preview(comparison.before, title: "Before")
                    preview(comparison.after, title: "After")
                }
            }
            if let trialNotice {
                Label(trialNotice, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if offerLossless {
                    Button("Try Lossless Cleanup") {
                        profile = .highQuality
                        resetTrial()
                    }.disabled(working)
                }
            }
            if let error {
                Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if let saved {
                Label("Saved \(saved.lastPathComponent)", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
                }.frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(alignment: .leading) {
                if token != nil {
                    ProgressView(activity, value: progress)
                }
            }
            .frame(height: 38)
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            HStack {
                if let saved {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                }
                Spacer()
                Button(token == nil ? "Done" : "Cancel Job") {
                    if let token {
                        token.cancel()
                        activity = "Cancelling…"
                    } else {
                        session.compressionPresented = false
                    }
                }.keyboardShortcut(.cancelAction).disabled(choosing)
                Button("Run Trial") { Task { await trial() } }
                    .disabled(working || input == nil || targetIssue != nil)
                Button(targetResult?.meetsTarget == false ? "Save Best Available PDF…" : "Save Smaller PDF…") { Task { await save() } }
                    .keyboardShortcut(.defaultAction).disabled(working || comparison == nil)
            }.fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
        }
        .padding(22)
        .frame(width: 690, height: 610)
        .interactiveDismissDisabled(working)
        .onChange(of: targetMode) { _ in resetTrial() }
        .onChange(of: targetText) { _ in resetTrial() }
        .onChange(of: targetUnit) { _ in resetTrial() }
        .task { await prepare() }
        .onDisappear { token?.cancel() }
    }

    private func resetTrial() {
        targetResult = nil
        comparison = nil
        error = nil
        saved = nil
        trialNotice = nil
        offerLossless = false
    }

    private func count(_ value: Int, _ noun: String) -> String {
        "\(value) \(noun)\(value == 1 ? "" : "s")"
    }

    private func preview(_ image: CGImage, title: String) -> some View {
        VStack {
            Text(title).font(.caption.bold())
            Image(decorative: image, scale: 1).resizable().scaledToFit().accessibilityLabel("\(title) page preview")
        }.frame(maxWidth: .infinity).frame(height: 235)
    }

    private func updateProgress(_ value: Double, for operation: WorkCancellation) {
        if token === operation { progress = max(progress, value) }
    }

    @MainActor private func prepare() async {
        let operation = WorkCancellation()
        token = operation
        activity = "Analyzing current PDF…"
        defer { token = nil }
        do {
            let request = try session.workingExportRequest()
            input = try await withTaskCancellationHandler(operation: {
                try await Task.detached {
                    try PDFCompression.prepare(request, cancellation: operation) { value in
                        Task { @MainActor in updateProgress(value, for: operation) }
                    }
                }.value
            }, onCancel: { operation.cancel() })
        } catch is CancellationError { error = "Analysis cancelled." }
        catch { self.error = error.localizedDescription }
    }

    @MainActor private func trial() async {
        guard !working, let input, targetIssue == nil else { return }
        let requestedTarget = targetMode ? try? targetUnit.bytes(targetText) : nil
        let operation = WorkCancellation(), chosen = (preset != .lossless && (input.analysis.estimates[preset.rawValue] ?? 0) == 0) ? CompressionPreset.lossless : preset, page = session.currentPage
        token = operation
        progress = 0
        comparison = nil
        targetResult = nil
        saved = nil
        error = nil
        trialNotice = nil
        offerLossless = false
        activity = "Compressing and verifying pages…"
        defer { token = nil }
        do {
            if let requestedTarget {
                let result = try await Task.detached {
                    try PDFCompression.targetTrial(input, targetBytes: requestedTarget, previewPage: page, cancellation: operation) { value, message in
                        Task { @MainActor in
                            updateProgress(value, for: operation)
                            if token === operation { activity = message }
                        }
                    }
                }.value
                targetResult = result
                comparison = result.comparison
            } else {
            comparison = try await Task.detached {
                try PDFCompression.trial(input, preset: chosen, previewPage: page, cancellation: operation) { value in
                    Task { @MainActor in updateProgress(value, for: operation) }
                }
            }.value
            }
        } catch is CancellationError { trialNotice = "Trial cancelled. Run another trial when ready." }
        catch TargetCompressionError.alreadyFits {
            trialNotice = TargetCompressionError.alreadyFits.localizedDescription
        }
        catch CompressionError.noSavings(let before, let after) {
            trialNotice = CompressionError.noSavings(before, after).localizedDescription
            offerLossless = chosen != .lossless
        } catch CompressionError.rejected("NO_ELIGIBLE_IMAGES") {
            trialNotice = "The images did not get smaller with this preset. Lossless cleanup can still check the PDF streams."
            offerLossless = true
        }
        catch { self.error = error.localizedDescription }
    }

    @MainActor private func save() async {
        guard !working, let input, comparison != nil,
              let window = session.documentWindow?.attachedSheet ?? NSApp.keyWindow else { return }
        choosing = true
        let stem = (session.name as NSString).deletingPathExtension
        let destination = await ExportCoordinator.chooseDestination(name: "\(stem)-compressed.pdf", type: .pdf, window: window)
        choosing = false
        guard let destination else { return }
        let operation = WorkCancellation()
        token = operation
        error = nil
        progress = 0
        activity = "Saving verified PDF…"
        let access = destination.startAccessingSecurityScopedResource()
        defer {
            if access { destination.stopAccessingSecurityScopedResource() }
            token = nil
        }
        do {
            try await Task.detached {
                try PDFCompression.save(input, to: destination, cancellation: operation) { value in
                    Task { @MainActor in updateProgress(value, for: operation) }
                }
            }.value
            saved = destination
            session.compressionPresented=false
            session.reviewPDFOutput(destination,kind:.compressed)
        } catch is CancellationError { error = "Save cancelled. You can save the verified trial again." }
        catch { self.error = error.localizedDescription }
    }
}
