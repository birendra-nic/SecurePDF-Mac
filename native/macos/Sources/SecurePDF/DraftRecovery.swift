import Foundation
import CryptoKit
import PDFKit
import Darwin

struct DraftMetadata: Codable, Sendable {
    let version = 1
    let name: String
    let sources: [ProtectedSource]

    enum CodingKeys: String, CodingKey { case name, sources, version }
    init(name: String, sources: [ProtectedSource]) {
        self.name = name
        self.sources = sources
    }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard try values.decode(Int.self, forKey: .version) == version else { throw DocumentError.invalidPDF }
        name = try values.decode(String.self, forKey: .name)
        sources = try values.decode([ProtectedSource].self, forKey: .sources)
        guard !sources.isEmpty, sources.count <= 100, sources.allSatisfy({ $0.url.isFileURL && $0.encryptedSnapshot == nil }) else {
            throw DocumentError.invalidPDF
        }
    }
}

struct DraftVersion: Codable, Equatable, Identifiable, Sendable {
    let id: UUID?
    let date: Date
    let bytes: Int
    let digest: Data?
    var page: Int? = nil
    var filename: String { id.map { "revision-" + $0.uuidString + ".pdf" } ?? "draft.pdf" }

    static func checksum(_ url: URL, token: WorkCancellation) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DraftFailure.damaged }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var hash = SHA256(), count = 0
        while true {
            try token.check()
            guard let block = try handle.read(upToCount: 256 * 1024), !block.isEmpty else { break }
            count += block.count
            guard count <= 104857600 else { throw DraftFailure.tooLarge }
            hash.update(data: block)
        }
        return Data(hash.finalize())
    }

    func verify(_ url: URL, token: WorkCancellation) throws {
        guard let digest else { return } // Pre-versioning drafts have no stored digest.
        guard try Self.checksum(url, token: token) == digest else { throw DraftFailure.damaged }
    }
}

enum DraftFailure: LocalizedError {
    case space, damaged, tooLarge, changed, unrelated
    var errorDescription: String? {
        switch self {
        case .space: return "Low disk space. Free space and retry or save a copy on another disk."
        case .tooLarge: return "Recovery limit is 100 MiB. Save a copy now."
        case .damaged: return "This checkpoint is missing or damaged. Try an earlier version or open the original."
        case .changed: return "The draft changed or is open elsewhere. Reopen Recover Unsaved Drafts."
        case .unrelated: return "Choose the same original file moved on this disk, or open the draft without it."
        }
    }
}

private struct DraftManifest: Codable {
    let format: Int
    let metadata: DraftMetadata
    let versions: [DraftVersion]
}

struct DraftRecord: Identifiable, Sendable {
    let id: UUID
    let metadata: DraftMetadata
    let versions: [DraftVersion]
    var date: Date { versions[0].date }
    var bytes: Int { versions.reduce(0) { $0 + $1.bytes } }
}

struct DraftChoice: Sendable {
    let record: DraftRecord
    let version: DraftVersion
    var original: URL? = nil
}

final class RecoveryLease: @unchecked Sendable {
    let directory: URL
    private let descriptor: Int32
    private let directoryID: FileIdentity
    private var manifestURL: URL { directory.appendingPathComponent("metadata.json") }
    private var legacyPDF: URL { directory.appendingPathComponent("draft.pdf") }
    var pdf: URL { (try? manifest()).map { directory.appendingPathComponent($0.versions[0].filename) } ?? legacyPDF }

    init?(directory: URL, marker: String, create: Bool) {
        guard Self.owned(directory, type: S_IFDIR, mode: 0o700) else { return nil }
        let flag = create ? O_CREAT | O_EXCL : 0
        let fd = Darwin.open(directory.appendingPathComponent(marker).path, O_RDWR | O_NOFOLLOW | O_CLOEXEC | flag, 0o600)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o777 == 0o600,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else { Darwin.close(fd); return nil }
        var folder = stat()
        guard lstat(directory.path, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR else {
            Darwin.close(fd)
            return nil
        }
        directoryID = FileIdentity(folder)
        self.directory = directory
        descriptor = fd
    }

    deinit { Darwin.close(descriptor) }

    static func owned(_ url: URL, type: mode_t, mode: mode_t) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_uid == getuid() &&
            info.st_mode & S_IFMT == type && info.st_mode & 0o777 == mode && (type != S_IFREG || info.st_nlink == 1)
    }

    private func manifest() throws -> DraftManifest {
        guard Self.owned(manifestURL, type: S_IFREG, mode: 0o600),
              (try manifestURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max) <= 256 * 1024 else {
            throw DraftFailure.damaged
        }
        let data = try Data(contentsOf: manifestURL)
        if let old = try? JSONDecoder().decode(DraftMetadata.self, from: data) {
            guard Self.owned(legacyPDF, type: S_IFREG, mode: 0o600) else { throw DraftFailure.damaged }
            let values = try legacyPDF.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard let date = values.contentModificationDate, let bytes = values.fileSize,
                  (1...104857600).contains(bytes) else { throw DraftFailure.damaged }
            let first = DraftVersion(id: nil, date: date, bytes: bytes, digest: nil)
            return DraftManifest(format: 1, metadata: old, versions: [first])
        }
        let result = try JSONDecoder().decode(DraftManifest.self, from: data)
        guard result.format == 2, (1...3).contains(result.versions.count),
              Set(result.versions.map(\.id)).count == result.versions.count,
              result.versions.allSatisfy({ (1...104857600).contains($0.bytes) &&
                  ($0.id == nil ? $0.digest == nil : $0.digest?.count == 32) }) else { throw DraftFailure.damaged }
        return result
    }

    func record(_ id: UUID) throws -> DraftRecord {
        let value = try manifest()
        return DraftRecord(id: id, metadata: value.metadata, versions: value.versions)
    }

    func file(for choice: DraftChoice) throws -> URL {
        let current = try manifest()
        guard choice.record.versions == current.versions,
              current.versions.contains(choice.version) else { throw DraftFailure.changed }
        let file = directory.appendingPathComponent(choice.version.filename)
        guard Self.owned(file, type: S_IFREG, mode: 0o600),
              try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == choice.version.bytes else {
            throw DraftFailure.damaged
        }
        return file
    }

    func read() throws -> DraftMetadata { try manifest().metadata }

    private func flushDirectory() throws {
        let fd = Darwin.open(directory.path, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw DraftFailure.changed }
        defer { Darwin.close(fd) }
        guard fsync(fd) == 0 else { throw DocumentError.io("Syncing recovery storage") }
    }

    func checkpoint(_ request: ExportRequest, metadata: DraftMetadata, token: WorkCancellation,
                    page: Int = 1, availableBytes: Int64? = nil, beforePublish: (() throws -> Void)? = nil) throws {
        try token.check()
        guard !request.requiresProtectedOutput, !metadata.sources.isEmpty,
              metadata.sources.allSatisfy({ $0.encryptedSnapshot == nil && $0.url.isFileURL }) else {
            throw PDFSecurityError.protectionRequired
        }
        let old = FileManager.default.fileExists(atPath: manifestURL.path) ? try manifest() : nil
        let capacity = availableBytes ?? (try? directory.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init)
        let estimate = old?.versions.first?.bytes ?? (try? request.snapshot.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if let capacity, capacity < Int64(estimate) + 8 * 1024 * 1024 { throw DraftFailure.space }
        let protections = metadata.sources + (old?.metadata.sources ?? [])
        let sources = protections.reduce(into: [ProtectedSource]()) { result, source in
            if !result.contains(where: { $0.url == source.url && $0.identity == source.identity }) { result.append(source) }
        }
        guard sources.count <= 100 else { throw DocumentError.io("Recording draft source protections") }
        let combined = DraftMetadata(name: metadata.name, sources: sources)
        let id = UUID()
        let url = directory.appendingPathComponent("revision-" + id.uuidString + ".pdf")
        try ExportCoordinator.export(request, to: url, cancellation: token, progress: { _ in }, requireNew: true)
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: url) } }
        guard Self.owned(url, type: S_IFREG, mode: 0o600),
              let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0 else { throw DraftFailure.damaged }
        guard bytes <= 104857600 else { throw DraftFailure.tooLarge }
        let latest = DraftVersion(id: id, date: Date(), bytes: bytes, digest: try DraftVersion.checksum(url, token: token),
                                  page: (1...request.pages.count).contains(page) ? page : 1)
        let versions = [latest] + Array((old?.versions ?? []).prefix(2))
        let data = try JSONEncoder().encode(DraftManifest(format: 2, metadata: combined, versions: versions))
        guard data.count <= 256 * 1024 else { throw DocumentError.io("Recording draft metadata") }
        // Make the new immutable file durable before switching the single commit pointer.
        // Older builds scavenge folders without draft.pdf. Migrate the locked
        // marker first. Both v1 and v2 manifests remain readable under it.
        if old?.format == 1 {
            let legacy = directory.appendingPathComponent(".securepdf-draft-v1")
            if Self.owned(legacy, type: S_IFREG, mode: 0o600) {
                try FileManager.default.moveItem(at: legacy, to: directory.appendingPathComponent(".securepdf-draft-v2"))
            }
        }
        try flushDirectory()
        try AtomicOutput.write(to: manifestURL, source: nil, cancellation: token,
                               prepare: { try data.write(to: $0) }, beforeCommit: beforePublish)
        published = true
        try flushDirectory()
        for expired in (old?.versions ?? []).dropFirst(2) {
            let file = directory.appendingPathComponent(expired.filename)
            if Self.owned(file, type: S_IFREG, mode: 0o600) { try? FileManager.default.removeItem(at: file) }
        }
    }

    func pruneUnpublished() {
        guard let value = try? manifest() else { return }
        let retained = Set(value.versions.map(\.filename))
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
            guard !retained.contains(name), name.hasSuffix(".pdf"),
                  let prefix = ["revision-", ".securepdf-export-"].first(where: { name.hasPrefix($0) }),
                  let id = UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(4))),
                  name == prefix + id.uuidString + ".pdf" else { continue }
            let file = directory.appendingPathComponent(name)
            if Self.owned(file, type: S_IFREG, mode: 0o600) { try? FileManager.default.removeItem(at: file) }
        }
    }

    func discard() {
        var folder = stat()
        guard Self.owned(directory, type: S_IFDIR, mode: 0o700),
              lstat(directory.path, &folder) == 0, FileIdentity(folder) == directoryID else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}

struct DraftStore: Sendable {
    private static let draftMarker = ".securepdf-draft-v2"
    private static let processMarker = ".securepdf-workspace-v1"
    let root: URL

    static func local() throws -> Self {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: false)
        return try Self(root: support.appendingPathComponent("SecurePDF Recovery", isDirectory: true))
    }

    init(root: URL) throws {
        if !FileManager.default.fileExists(atPath: root.path) {
            do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
            catch { guard RecoveryLease.owned(root, type: S_IFDIR, mode: 0o700) else { throw error } }
        }
        guard RecoveryLease.owned(root, type: S_IFDIR, mode: 0o700) else { throw DocumentError.io("Opening private recovery storage") }
        self.root = root
    }

    private func create(prefix: String, marker: String) throws -> RecoveryLease {
        let directory = root.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        guard let lease = RecoveryLease(directory: directory, marker: marker, create: true) else {
            try? FileManager.default.removeItem(at: directory)
            throw DocumentError.io("Locking private recovery storage")
        }
        return lease
    }

    func createDraft() throws -> RecoveryLease { try create(prefix: "draft-", marker: Self.draftMarker) }
    func createProcessWorkspace() throws -> RecoveryLease { try create(prefix: "work-", marker: Self.processMarker) }

    func claim(_ id: UUID) -> RecoveryLease? {
        let directory = root.appendingPathComponent("draft-" + id.uuidString)
        var info = stat()
        let marker = lstat(directory.appendingPathComponent(Self.draftMarker).path, &info) == 0
            ? Self.draftMarker : ".securepdf-draft-v1"
        return RecoveryLease(directory: directory, marker: marker, create: false)
    }

    func records() -> [DraftRecord] {
        children().compactMap { url in
            guard let id = identifier(url, prefix: "draft-"), let lease = claim(id) else { return nil }
            return try? lease.record(id)
        }.sorted { $0.date > $1.date }
    }

    func scavenge(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-24 * 60 * 60)
        for url in children() {
            guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  date < cutoff else { continue }
            if identifier(url, prefix: "work-") != nil,
               let lease = RecoveryLease(directory: url, marker: Self.processMarker, create: false) {
                lease.discard()
            } else if let id = identifier(url, prefix: "draft-"), let lease = claim(id) {
                if !FileManager.default.fileExists(atPath: url.appendingPathComponent("metadata.json").path),
                   !FileManager.default.fileExists(atPath: url.appendingPathComponent("draft.pdf").path) {
                    lease.discard()
                } else { lease.pruneUnpublished() }
            }
        }
    }

    private func children() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    }

    private func identifier(_ url: URL, prefix: String) -> UUID? {
        let name = url.lastPathComponent
        guard name.hasPrefix(prefix), let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
              name == prefix + id.uuidString else { return nil }
        return id
    }
}

struct DraftPreview: Sendable {
    let image: ThumbnailImage
    let page: Int
    let pages: Int
    let sourceAvailable: Bool
}

extension DraftMetadata {
    var originalAvailable: Bool {
        guard let source = sources.first else { return false }
        return (try? ProtectedSource(url: source.url))?.identity == source.identity
    }

    func locating(_ url: URL?) throws -> Self {
        guard let url else { return self }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard let original = sources.first, let moved = try? ProtectedSource(url: url),
              moved.identity == original.identity else { throw DraftFailure.unrelated }
        let all = [moved] + sources.filter { $0.url != moved.url || $0.identity != moved.identity }
        guard all.count <= 100 else { throw DraftFailure.unrelated }
        return Self(name: name, sources: all)
    }
}

extension DraftStore {
    func preview(_ choice: DraftChoice, token: WorkCancellation) throws -> DraftPreview {
        guard let lease = claim(choice.record.id) else { throw DraftFailure.changed }
        defer { withExtendedLifetime(lease) {} }
        let file = try lease.file(for: choice)
        try choice.version.verify(file, token: token)
        try token.check()
        let position = choice.version.page ?? 1
        guard let pdf = PDFDocument(url: file), !pdf.isEncrypted, (1...1000).contains(pdf.pageCount),
              (1...pdf.pageCount).contains(position), let first = pdf.page(at: position - 1) else { throw DraftFailure.damaged }
        let box = first.bounds(for: .cropBox)
        guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { throw DraftFailure.damaged }
        let ratio = 480 / max(box.width, box.height)
        let thumbnail = first.thumbnail(of: NSSize(width: ceil(box.width * ratio), height: ceil(box.height * ratio)), for: .cropBox)
        guard let image = thumbnail.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw DraftFailure.damaged }
        return DraftPreview(image: ThumbnailImage(image), page: position, pages: pdf.pageCount,
                            sourceAvailable: try lease.read().originalAvailable)
    }
}
