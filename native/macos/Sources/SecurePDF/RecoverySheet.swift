import SwiftUI
import UniformTypeIdentifiers

struct RecoverySheet: View {
    @ObservedObject var session: DocumentSession
    @State private var selected: UUID?
    @State private var discard: DraftRecord?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Recover Unsaved Drafts", systemImage: "clock.arrow.circlepath").font(.title2.bold())
            Text("Review the last three saved checkpoints per draft on this Mac. Changes made after the last checkpoint may be missing.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if session.recoveryRecords.isEmpty {
                Text("No inactive drafts are available.").frame(maxWidth: .infinity, minHeight: 100)
            } else {
                HStack(spacing: 16) {
                    List(session.recoveryRecords, selection: $selected) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.metadata.name).lineLimit(2).truncationMode(.middle)
                            Text(item.date.formatted()).font(.caption)
                            Text(ByteCountFormatter.string(fromByteCount: Int64(item.bytes), countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 4).tag(item.id)
                    }.frame(width: 220)
                    if let record = session.recoveryRecords.first(where: { $0.id == selected }) {
                        DraftDetails(session: session, record: record, discard: { discard = record })
                            .id(record.id)
                    } else { Text("Choose a draft to preview it.").frame(maxWidth: .infinity) }
                }.frame(height: 364)
            }
            Divider()
            HStack {
                if let error { Text(error).foregroundStyle(.red) }
                Spacer()
                Button("Done") { session.recoveryPresented = false }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 692)
        .onAppear { selected = session.recoveryRecords.first?.id }
        .confirmationDialog("Discard all versions of this draft?", isPresented: Binding(
            get: { discard != nil }, set: { if !$0 { discard = nil } }
        ), presenting: discard) { record in
            Button("Discard All Versions", role: .destructive) {
                if session.discardRecovery(record) {
                    selected = session.recoveryRecords.first?.id
                    error = nil
                } else { error = DraftFailure.changed.errorDescription }
            }
        } message: { record in Text("This removes recovery copies of \(record.metadata.name) from this Mac. The original file stays untouched.") }
    }
}

private struct DraftDetails: View {
    @ObservedObject var session: DocumentSession
    let record: DraftRecord
    let discard: () -> Void
    @State private var index = 0
    @State private var preview: DraftPreview?
    @State private var failure: String?
    @State private var locating = false
    @State private var original: URL?
    @State private var error: String?

    private var choice: DraftChoice { DraftChoice(record: record, version: record.versions[index], original: original) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("Version", selection: Binding(get: { index }, set: {
                preview = nil
                failure = nil
                error = nil
                index = $0
            })) {
                ForEach(record.versions.indices, id: \.self) { i in
                    Text("\(i == 0 ? "Latest" : "Earlier \(i)") · \(record.versions[i].date.formatted(date: .abbreviated, time: .standard))").tag(i)
                }
            }
            Group {
                if let preview {
                    Image(preview.image.image, scale: 1, label: Text("Page \(preview.page) preview of \(record.metadata.name)")).resizable().scaledToFit()
                } else if let failure { Text(failure).foregroundStyle(.secondary) }
                else { ProgressView("Checking draft…") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(6).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            if let preview {
                Text("Page \(preview.page) of \(preview.pages) · " + (index == 0 ? "Save Copy clears this draft’s history." : "Opens separately and keeps newer versions.")).font(.caption)
                if !preview.sourceAvailable {
                    HStack {
                        Text(original?.lastPathComponent ?? "Original unavailable. Opening still works.").font(.caption).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Locate Original…") { locating = true }.controlSize(.small)
                    }
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Button("Discard…", role: .destructive, action: discard).disabled(preview == nil && failure == nil)
                Spacer()
                Button(session.document == nil ? "Open Draft" : "Open in New Tab") {
                    do { try session.openRecovery(choice) }
                    catch { self.error = error.localizedDescription }
                }.disabled(preview == nil || session.busy).buttonStyle(.borderedProminent)
            }
        }
        .fileImporter(isPresented: $locating, allowedContentTypes: [.pdf]) { result in
            guard case .success(let url) = result else { return }
            do { _ = try record.metadata.locating(url); original = url; error = nil }
            catch { self.error = error.localizedDescription }
        }
        .task(id: index) {
            do {
                try await Task.sleep(nanoseconds: 120_000_000)
                let result = try await session.previewDraft(choice)
                try Task.checkCancellation()
                preview = result
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
