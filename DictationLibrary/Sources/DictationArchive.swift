import CloudKit
import CryptoKit
import Foundation
import SpeechKit

public struct DictationCatchUpReport: Equatable, Sendable {
    public let newCaptureCount: Int
    public let newResultCount: Int
    public let cloudDeletionCount: Int
    public let problems: [String]
}

public struct DictationReplicationReport: Equatable, Sendable {
    public let fetchedCount: Int
    public let presentCount: Int
    public let failures: [UUID: String]
    public let capacityExceeded: Bool
}

public struct DictationRestorationReport: Equatable, Sendable {
    public let captureCount: Int
    public let resultCount: Int
    public let originalCount: Int
    public let missingOriginalCaptureIDs: [UUID]
}

public struct DictationExportManifest: Codable, Equatable, Sendable {
    public struct Account: Codable, Equatable, Sendable { public let hash: String }
    public struct Freshness: Codable, Equatable, Sendable {
        public let lastCatchUpAt: Date?
        public let catchUpReachedEnd: Bool
    }
    public struct Completeness: Codable, Equatable, Sendable {
        public let captureCount: Int
        public let resultCount: Int
        public let audioPresentCount: Int
        public let missingAudioCaptureIDs: [UUID]
        public let problems: [String]
    }
    public struct File: Codable, Equatable, Sendable {
        public let path: String
        public let byteCount: Int64
        public let sha256: String
    }

    public let formatVersion: Int
    public let account: Account
    public let createdAt: Date
    public let complete: Bool
    public let freshness: Freshness
    public let completeness: Completeness
    public let files: [File]
}

public struct DictationExport: Equatable, Sendable {
    public let directory: URL
    public let manifest: DictationExportManifest
}

public struct DictationCatalogCursor: Codable, Equatable, Sendable {
    let generation: UUID
    let revision: Int64
}

public struct DictationCatalogChanges: Equatable, Sendable {
    public let entries: [DictationArchiveEntry]
    public let isComplete: Bool
    public let cursor: DictationCatalogCursor
}

struct ArchiveCatalog: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var revision: Int64
        var results: Set<UUID>
        var outbox: Set<UUID>
        var hasOriginal: Bool
    }

    static let formatVersion = 1
    static let file = "catalog.plist"
    static let dirtyMarker = "catalog.dirty"

    var formatVersion = ArchiveCatalog.formatVersion
    var generation: UUID
    var revision: Int64
    var byteCount: Int64
    var captures: [UUID: Entry]

    mutating func touch(_ id: UUID, _ change: (inout Entry) -> Void) {
        guard var entry = captures[id] else { return }
        let before = entry
        change(&entry)
        guard entry != before else { return }
        if entry.results.union(entry.outbox) != before.results.union(before.outbox) || entry.hasOriginal != before.hasOriginal {
            revision += 1
            entry.revision = revision
        }
        captures[id] = entry
    }

    mutating func insert(_ id: UUID, results: Set<UUID>, outbox: Set<UUID>, hasOriginal: Bool) {
        revision += 1
        captures[id] = Entry(revision: revision, results: results, outbox: outbox, hasOriginal: hasOriginal)
    }
}

public actor DictationArchive {
    private struct State: Codable {
        var token: Data?
        var lastCatchUpAt: Date?
        var reachedEnd = false
        var problems: [String] = []
        var catalog: UUID?
    }

    private struct LoadedCatalogs: Sendable {
        let catalogs: [String: ArchiveCatalog]
        let byteCount: Int64
    }

    static let retainedExportCount = 2
    private static let stagingOriginal = "original.caf.partial"
    static let manifestFormatVersion = 1
    private let files: LibraryFiles
    private let capacity: LibraryCapacity
    private let cloud: any LibraryCloud
    private let chunkBytes: Int
    private var downloads: [String: Task<URL, any Error>] = [:]
    private var catalogs: [String: ArchiveCatalog] = [:]
    private var catalogLoad: Task<LoadedCatalogs, any Error>?
    private var mutations: [String: Int] = [:]
    private var recoveredPartitions: Set<String> = []

    public init(directory: URL, capacityBytes: Int64, containerIdentifier: String) throws {
        try self.init(directory: directory, capacityBytes: capacityBytes, cloud: CloudKitLibraryCloud(containerIdentifier: containerIdentifier))
    }

    init(directory: URL, capacityBytes: Int64, cloud: any LibraryCloud, chunkBytes: Int = DictationLibrarySchema.chunkBytes) throws {
        guard capacityBytes > 0 else { throw DictationLibraryError.invalidConfiguration }
        files = LibraryFiles(root: directory)
        self.cloud = cloud
        self.chunkBytes = chunkBytes
        try RecordingFileSystem.createProtectedDirectory(directory)
        capacity = LibraryCapacity(limit: capacityBytes)
    }

    @discardableResult public func refresh() async throws -> DictationCatchUpReport {
        let account = try await verifiedAccount()
        let partition = files.partition(account)
        _ = try await loadedCatalog(partition)
        var state = try loadState(partition)
        var newCaptures = 0
        var newResults = 0
        var deletions = 0
        var mutating = false
        defer { if mutating { endMutation(partition) } }
        do {
            if !recoveredPartitions.contains(partition.lastPathComponent) {
                let recovered = try await recoverProblems(&state, in: partition, account: account)
                newCaptures += recovered.captures
                newResults += recovered.results
                recoveredPartitions.insert(partition.lastPathComponent)
            }
            while true {
                let page: LibraryCloudPage
                do { page = try await cloud.changes(since: state.token, desiredKeys: DictationLibrarySchema.metadataKeys) }
                catch LibraryCloudError.tokenExpired { state.token = nil; continue }
                catch LibraryCloudError.zoneMissing {
                    guard state.token == nil else { throw DictationLibraryError.cloudDeletedRequiresDecision }
                    break
                }
                guard try await cloud.accountIdentifier() == account else { throw DictationLibraryError.accountChanged }
                if !page.records.isEmpty, !mutating {
                    try beginMutation(partition)
                    mutating = true
                }
                for record in page.records {
                    switch try applyIsolated(record, in: partition, problems: &state.problems) {
                    case .newCapture?: newCaptures += 1
                    case .newResult?: newResults += 1
                    case .ignored?, .unchanged?, nil: break
                    }
                }
                deletions += page.deletedCount
                if page.token != state.token || !page.records.isEmpty {
                    state.token = page.token
                    state.reachedEnd = false
                    try writeState(state, in: partition)
                }
                if !page.moreComing { break }
            }
        } catch {
            if state.reachedEnd {
                state.reachedEnd = false
                try? writeState(state, in: partition)
            }
            throw error
        }
        state.lastCatchUpAt = .now
        state.reachedEnd = true
        try writeState(state, in: partition)
        return DictationCatchUpReport(newCaptureCount: newCaptures, newResultCount: newResults, cloudDeletionCount: deletions, problems: state.problems)
    }

    public func changes(since cursor: DictationCatalogCursor?) async throws -> DictationCatalogChanges {
        let partition = files.partition(try await verifiedAccount())
        let catalog = try await loadedCatalog(partition)
        let complete = cursor == nil || cursor?.generation != catalog.generation || (cursor?.revision ?? 0) > catalog.revision
        let since = complete ? Int64.min : cursor?.revision ?? Int64.min
        let ids = catalog.captures.compactMap { $0.value.revision > since ? $0.key : nil }
        let next = DictationCatalogCursor(generation: catalog.generation, revision: catalog.revision)
        return DictationCatalogChanges(entries: try await Self.readEntries(ids, in: partition), isComplete: complete, cursor: next)
    }

    public func entries() async throws -> [DictationArchiveEntry] {
        try await changes(since: nil).entries
    }

    @concurrent private static func readEntries(_ ids: [UUID], in partition: URL) async throws -> [DictationArchiveEntry] {
        try ids.map { id in
            let folder = partition.appending(path: "captures/\(id.uuidString)", directoryHint: .isDirectory)
            let capture = try LibraryFiles.read(DictationCapture.self, at: folder.appending(path: "capture.json"))
            let results = try (LibraryFiles.results(inDirectory: folder.appending(path: "results")) + LibraryFiles.results(inDirectory: folder.appending(path: "outbox")))
                .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
            let original = folder.appending(path: "original.caf")
            return DictationArchiveEntry(capture: capture, results: results, originalURL: FileManager.default.fileExists(atPath: original.path) ? original : nil, published: true)
        }.sorted { $0.capture.startedAt > $1.capture.startedAt }
    }

    public func addResult(_ result: DictationResultVersion, session: DictationAccountSession) async throws {
        let account = session.accountIdentifier
        let partition = files.partition(account)
        _ = try await loadedCatalog(partition)
        let folder = captureFolder(result.captureID, in: partition)
        guard FileManager.default.fileExists(atPath: folder.appending(path: "capture.json").path) else { throw DictationLibraryError.invalidCapture(result.captureID) }
        let payload = try LibraryFiles.encode(result)
        let name = "\(result.id.uuidString).json"
        let existing = ["results", "outbox"].map { folder.appending(path: "\($0)/\(name)") }.first { FileManager.default.fileExists(atPath: $0.path) }
        if let existing {
            guard try Data(contentsOf: existing) == payload else { throw DictationLibraryError.contentConflict(result.id.uuidString) }
        } else {
            let destination = folder.appending(path: "outbox/\(name)")
            try beginMutation(partition)
            defer { endMutation(partition) }
            try RecordingFileSystem.createProtectedDirectory(destination.deletingLastPathComponent())
            try write(payload, to: destination)
            indexCapture(result.captureID, in: partition)
            catalogs[partition.lastPathComponent]?.touch(result.captureID) { $0.outbox.insert(result.id) }
        }
    }

    public func publishPendingResults(session: DictationAccountSession) async throws {
        let account = session.accountIdentifier
        let partition = files.partition(account)
        let pendingCaptures = try await loadedCatalog(partition).captures.filter { !$0.value.outbox.isEmpty }.map(\.key)
        guard !pendingCaptures.isEmpty else { return }
        guard try await verifiedAccount() == account else { throw DictationLibraryError.accountChanged }
        try beginMutation(partition)
        defer { endMutation(partition) }
        for captureID in pendingCaptures {
            let folder = captureFolder(captureID, in: partition)
            for pending in try LibraryFiles.resultFiles(inDirectory: folder.appending(path: "outbox")) {
                let payload = try Data(contentsOf: pending)
                let result = try LibraryFiles.decode(DictationResultVersion.self, from: payload)
                guard pending.deletingPathExtension().lastPathComponent == result.id.uuidString, result.captureID == captureID else {
                    throw DictationLibraryError.invalidRecord(pending.lastPathComponent)
                }
                guard try await cloud.accountIdentifier() == account else { throw DictationLibraryError.accountChanged }
                do { try await cloud.create(DictationLibrarySchema.record(type: DictationLibrarySchema.resultRecordType, name: DictationLibrarySchema.resultName(result.id), payload: payload, hash: LibraryFiles.hash(payload))) }
                catch let error as DictationLibraryError { throw error }
                catch { throw DictationLibraryError.cloudFailure(domain: (error as NSError).domain, code: (error as NSError).code) }
                guard try await cloud.accountIdentifier() == account else { throw DictationLibraryError.accountChanged }
                let confirmed = folder.appending(path: "results/\(result.id.uuidString).json")
                try RecordingFileSystem.createProtectedDirectory(confirmed.deletingLastPathComponent())
                if FileManager.default.fileExists(atPath: confirmed.path) {
                    guard try Data(contentsOf: confirmed) == payload else { throw DictationLibraryError.contentConflict(result.id.uuidString) }
                    try remove(pending)
                } else if FileManager.default.fileExists(atPath: pending.path) {
                    try FileManager.default.moveItem(at: pending, to: confirmed)
                } else {
                    try write(payload, to: confirmed)
                }
                catalogs[partition.lastPathComponent]?.touch(captureID) {
                    $0.outbox.remove(result.id)
                    $0.results.insert(result.id)
                }
            }
        }
    }

    public func reseedPublication(session: DictationAccountSession) async throws -> DictationRestorationReport {
        let account = try await verifiedAccount()
        guard account == session.accountIdentifier else { throw DictationLibraryError.accountChanged }
        let partition = files.partition(account)
        _ = try await loadedCatalog(partition)
        var state = try loadState(partition)
        state.token = nil
        state.reachedEnd = false
        try writeState(state, in: partition)
        var captureCount = 0
        var resultCount = 0
        var originalCount = 0
        var missing: [UUID] = []
        for capture in try captures(in: partition) {
            let folder = captureFolder(capture.id, in: partition)
            let payload = try Data(contentsOf: folder.appending(path: "capture.json"))
            try await restoreRecord(DictationLibrarySchema.record(type: DictationLibrarySchema.captureRecordType, name: DictationLibrarySchema.captureName(capture.id), payload: payload, hash: LibraryFiles.hash(payload)), account: account)
            captureCount += 1
            for result in try results(in: folder) {
                let pending = folder.appending(path: "outbox/\(result.id.uuidString).json")
                let confirmed = folder.appending(path: "results/\(result.id.uuidString).json")
                let data = try Data(contentsOf: FileManager.default.fileExists(atPath: pending.path) ? pending : confirmed)
                try await restoreRecord(DictationLibrarySchema.record(type: DictationLibrarySchema.resultRecordType, name: DictationLibrarySchema.resultName(result.id), payload: data, hash: LibraryFiles.hash(data)), account: account)
                resultCount += 1
            }
            let original = folder.appending(path: "original.caf")
            guard FileManager.default.fileExists(atPath: original.path) else { missing.append(capture.id); continue }
            guard try LibraryFiles.hashFile(original) == capture.originalSHA256 else { throw DictationLibraryError.contentConflict(capture.id.uuidString) }
            let input = try FileHandle(forReadingFrom: original)
            defer { try? input.close() }
            var index = 0
            while let bytes = try input.read(upToCount: chunkBytes), !bytes.isEmpty {
                let staging = folder.appending(path: "restore-\(UUID().uuidString).part")
                try write(bytes, to: staging)
                do {
                    let record = DictationLibrarySchema.record(type: DictationLibrarySchema.chunkRecordType, name: DictationLibrarySchema.chunkName(capture.id, index: index), payload: Data(), hash: LibraryFiles.hash(bytes))
                    record[DictationLibrarySchema.originalAssetKey] = CKAsset(fileURL: staging)
                    try await restoreRecord(record, account: account)
                    try remove(staging)
                } catch {
                    try? remove(staging)
                    throw error
                }
                index += 1
            }
            originalCount += 1
        }
        return DictationRestorationReport(captureCount: captureCount, resultCount: resultCount, originalCount: originalCount, missingOriginalCaptureIDs: missing)
    }

    private func restoreRecord(_ record: CKRecord, account: String) async throws {
        guard try await verifiedAccount() == account else { throw DictationLibraryError.accountChanged }
        try await cloud.create(record)
        guard try await verifiedAccount() == account else { throw DictationLibraryError.accountChanged }
    }

    public func original(for id: UUID) async throws -> URL {
        let account = try await verifiedAccount()
        _ = try await loadedCatalog(files.partition(account))
        let key = "\(account)/\(id.uuidString)"
        if let task = downloads[key] { return try await task.value }
        let task = Task { try await downloadOriginal(id, account: account) }
        downloads[key] = task
        defer { downloads[key] = nil }
        return try await task.value
    }

    private func downloadOriginal(_ id: UUID, account: String) async throws -> URL {
        let partition = files.partition(account)
        let folder = captureFolder(id, in: partition)
        guard FileManager.default.fileExists(atPath: folder.appending(path: "capture.json").path) else { throw DictationLibraryError.invalidCapture(id) }
        let capture = try LibraryFiles.read(DictationCapture.self, at: folder.appending(path: "capture.json"))
        let destination = folder.appending(path: "original.caf")
        if FileManager.default.fileExists(atPath: destination.path) {
            if catalogs[partition.lastPathComponent]?.captures[id]?.hasOriginal != true {
                try beginMutation(partition)
                defer { endMutation(partition) }
                indexCapture(id, in: partition)
                catalogs[partition.lastPathComponent]?.touch(id) { $0.hasOriginal = true }
            }
            return destination
        }
        guard let byteCount = capture.originalByteCount, let sha = capture.originalSHA256 else { throw DictationLibraryError.noAudio }
        let staging = folder.appending(path: Self.stagingOriginal)
        try RecordingFileSystem.remove(staging)
        try capacity.reserve(byteCount)
        var retained = false
        defer { if !retained { capacity.release(byteCount) } }
        FileManager.default.createFile(atPath: staging.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let output = try FileHandle(forWritingTo: staging)
        defer { try? output.close() }
        var hash = SHA256()
        var receivedBytes: Int64 = 0
        let chunkCount = Int((byteCount + Int64(chunkBytes) - 1) / Int64(chunkBytes))
        do {
            for index in 0..<chunkCount {
                let bytes = try await cloud.originalChunk(CKRecord.ID(recordName: DictationLibrarySchema.chunkName(id, index: index), zoneID: DictationLibrarySchema.zone))
                guard try await cloud.accountIdentifier() == account else { throw DictationLibraryError.accountChanged }
                let expectedBytes = min(Int64(chunkBytes), byteCount - receivedBytes)
                guard Int64(bytes.count) == expectedBytes else { throw DictationLibraryError.contentConflict(id.uuidString) }
                hash.update(data: bytes)
                try output.write(contentsOf: bytes)
                receivedBytes += Int64(bytes.count)
            }
            try output.synchronize()
            guard receivedBytes == byteCount, LibraryFiles.hex(hash.finalize()) == sha else { throw DictationLibraryError.contentConflict(id.uuidString) }
            try beginMutation(partition)
            defer { endMutation(partition) }
            try FileManager.default.moveItem(at: staging, to: destination)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: destination.path)
            try RecordingFileSystem.syncDirectory(folder)
            retained = true
            catalogs[partition.lastPathComponent]?.byteCount += byteCount
            indexCapture(id, in: partition)
            catalogs[partition.lastPathComponent]?.touch(id) { $0.hasOriginal = true }
        } catch {
            try? RecordingFileSystem.remove(staging)
            throw error
        }
        return destination
    }

    @discardableResult public func retainAllOriginals() async throws -> DictationReplicationReport {
        let partition = files.partition(try await verifiedAccount())
        let catalog = try await loadedCatalog(partition)
        var fetched = 0
        let present = catalog.captures.values.count { $0.hasOriginal }
        var failures: [UUID: String] = [:]
        var exceeded = false
        let missing = catalog.captures.filter { !$0.value.hasOriginal }.map(\.key)
        guard !missing.isEmpty else { return DictationReplicationReport(fetchedCount: 0, presentCount: present, failures: [:], capacityExceeded: false) }
        try beginMutation(partition)
        defer { endMutation(partition) }
        for id in missing {
            do {
                _ = try await original(for: id)
                fetched += 1
            } catch DictationLibraryError.capacityExceeded {
                exceeded = true
                failures[id] = "capacity"
                break
            } catch DictationLibraryError.accountChanged {
                throw DictationLibraryError.accountChanged
            } catch {
                failures[id] = String(describing: error)
            }
        }
        return DictationReplicationReport(fetchedCount: fetched, presentCount: present, failures: failures, capacityExceeded: exceeded)
    }

    public func export(to exportsRoot: URL) async throws -> DictationExport {
        let account = try await verifiedAccount()
        let partition = files.partition(account)
        let state = try loadState(partition)
        let accountDirectory = exportsRoot.appending(path: LibraryFiles.hash(Data(account.utf8)), directoryHint: .isDirectory)
        try RecordingFileSystem.createProtectedDirectory(accountDirectory)
        for stale in try FileManager.default.contentsOfDirectory(at: accountDirectory, includingPropertiesForKeys: nil) where stale.lastPathComponent.hasPrefix(".staging-") {
            try RecordingFileSystem.remove(stale)
        }
        let staging = accountDirectory.appending(path: ".staging-\(UUID().uuidString)", directoryHint: .isDirectory)
        try RecordingFileSystem.createProtectedDirectory(staging)
        let manifest: DictationExportManifest
        do {
            manifest = try stage(into: staging, partition: partition, account: account, state: state)
            try LibraryFiles.write(manifest, to: staging.appending(path: "manifest.json"))
        } catch {
            try? RecordingFileSystem.remove(staging)
            throw error
        }
        let final = accountDirectory.appending(path: "\(Self.timestamp(manifest.createdAt))-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: staging, to: final)
        try RecordingFileSystem.syncDirectory(accountDirectory)
        let sealed = try FileManager.default.contentsOfDirectory(at: accountDirectory, includingPropertiesForKeys: nil)
            .filter { !$0.lastPathComponent.hasPrefix(".") && $0.lastPathComponent != final.lastPathComponent }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in sealed.dropFirst(Self.retainedExportCount - 1) { try RecordingFileSystem.remove(old) }
        return DictationExport(directory: final, manifest: manifest)
    }

    private func stage(into staging: URL, partition: URL, account: String, state: State) throws -> DictationExportManifest {
        var entries: [DictationExportManifest.File] = []
        var missing: [UUID] = []
        var resultCount = 0
        let captures = try captures(in: partition).sorted { $0.id.uuidString < $1.id.uuidString }
        for capture in captures {
            let source = captureFolder(capture.id, in: partition)
            let target = staging.appending(path: "captures/\(capture.id.uuidString)", directoryHint: .isDirectory)
            try RecordingFileSystem.createProtectedDirectory(target.appending(path: "results"))
            try link(source.appending(path: "capture.json"), into: target.appending(path: "capture.json"), root: staging, files: &entries)
            for directory in ["results", "outbox"] {
                for result in try LibraryFiles.results(inDirectory: source.appending(path: directory)) {
                    let name = "results/\(result.id.uuidString).json"
                    try link(source.appending(path: "\(directory)/\(result.id.uuidString).json"), into: target.appending(path: name), root: staging, files: &entries)
                    resultCount += 1
                }
            }
            let original = source.appending(path: "original.caf")
            if FileManager.default.fileExists(atPath: original.path), let sha = capture.originalSHA256 {
                try link(original, into: target.appending(path: "original.caf"), root: staging, files: &entries, sha256: sha)
            } else {
                missing.append(capture.id)
            }
        }
        let complete = state.reachedEnd && state.problems.isEmpty && missing.isEmpty
        return DictationExportManifest(
            formatVersion: Self.manifestFormatVersion,
            account: .init(hash: LibraryFiles.hash(Data(account.utf8))),
            createdAt: .now,
            complete: complete,
            freshness: .init(lastCatchUpAt: state.lastCatchUpAt, catchUpReachedEnd: state.reachedEnd),
            completeness: .init(captureCount: captures.count, resultCount: resultCount, audioPresentCount: captures.count - missing.count, missingAudioCaptureIDs: missing, problems: state.problems),
            files: entries.sorted { $0.path < $1.path }
        )
    }

    private func link(_ source: URL, into destination: URL, root: URL, files entries: inout [DictationExportManifest.File], sha256: String? = nil) throws {
        do { try FileManager.default.linkItem(at: source, to: destination) }
        catch { try FileManager.default.copyItem(at: source, to: destination) }
        let size = Int64(try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let path = String(destination.path.dropFirst(root.path.count + 1))
        let digest = try LibraryFiles.hashFile(destination)
        if let sha256, digest != sha256 { throw DictationLibraryError.contentConflict(path) }
        entries.append(.init(path: path, byteCount: size, sha256: digest))
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let fraction = Int64(date.timeIntervalSince1970.truncatingRemainder(dividingBy: 1) * 1_000_000_000)
        return formatter.string(from: date) + String(format: "-%09lld", fraction)
    }

    private enum Applied { case newCapture, newResult, unchanged, ignored }

    private struct RecordProblem: Error {
        let kind: String
    }

    private func recoverProblems(_ state: inout State, in partition: URL, account: String) async throws -> (captures: Int, results: Int) {
        let names = Set(state.problems.compactMap { $0.split(separator: " ", maxSplits: 1).first.map(String.init) }).sorted()
        guard !names.isEmpty else { return (0, 0) }
        let ids = names.map { CKRecord.ID(recordName: $0, zoneID: DictationLibrarySchema.zone) }
        let fetched = try await cloud.records(ids, desiredKeys: DictationLibrarySchema.metadataKeys)
        guard try await cloud.accountIdentifier() == account else { throw DictationLibraryError.accountChanged }
        try beginMutation(partition)
        defer { endMutation(partition) }
        var recovered = (captures: 0, results: 0)
        for id in ids {
            guard let record = fetched[id] else {
                state.problems.removeAll { $0.hasPrefix("\(id.recordName) ") }
                continue
            }
            switch try applyIsolated(record, in: partition, problems: &state.problems) {
            case .newCapture?: recovered.captures += 1
            case .newResult?: recovered.results += 1
            case .ignored?, .unchanged?, nil: break
            }
        }
        try writeState(state, in: partition)
        return recovered
    }

    private func applyIsolated(_ record: CKRecord, in partition: URL, problems: inout [String]) throws -> Applied? {
        let name = record.recordID.recordName
        problems.removeAll { $0.hasPrefix("\(name) ") }
        do { return try apply(record, in: partition) }
        catch let problem as RecordProblem {
            problems.append("\(name) \(problem.kind)")
            return nil
        }
    }

    private func apply(_ record: CKRecord, in partition: URL) throws -> Applied {
        let name = record.recordID.recordName
        let payload: Data
        let destination: URL
        let captureID: UUID
        let resultID: UUID?
        switch record.recordType {
        case DictationLibrarySchema.captureRecordType:
            let capture = try payloadOf(record, as: DictationCapture.self)
            guard name == DictationLibrarySchema.captureName(capture.value.id) else { throw RecordProblem(kind: "invalidRecord") }
            payload = capture.data
            captureID = capture.value.id
            resultID = nil
            destination = captureFolder(captureID, in: partition).appending(path: "capture.json")
        case DictationLibrarySchema.resultRecordType:
            let result = try payloadOf(record, as: DictationResultVersion.self)
            guard name == DictationLibrarySchema.resultName(result.value.id) else { throw RecordProblem(kind: "invalidRecord") }
            payload = result.data
            captureID = result.value.captureID
            resultID = result.value.id
            destination = captureFolder(captureID, in: partition).appending(path: "results/\(result.value.id.uuidString).json")
        default:
            return .ignored
        }
        if resultID != nil {
            let pending = destination.deletingLastPathComponent().deletingLastPathComponent().appending(path: "outbox/\(destination.lastPathComponent)")
            if FileManager.default.fileExists(atPath: pending.path) {
                guard try Data(contentsOf: pending) == payload else { throw RecordProblem(kind: "contentConflict") }
                try remove(pending)
            }
        }
        let applied: Applied
        if FileManager.default.fileExists(atPath: destination.path) {
            guard try Data(contentsOf: destination) == payload else { throw RecordProblem(kind: "contentConflict") }
            applied = .unchanged
        } else {
            try RecordingFileSystem.createProtectedDirectory(destination.deletingLastPathComponent())
            try write(payload, to: destination)
            try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: destination.path)
            applied = resultID == nil ? .newCapture : .newResult
        }
        indexCapture(captureID, in: partition)
        if let resultID {
            catalogs[partition.lastPathComponent]?.touch(captureID) {
                $0.outbox.remove(resultID)
                $0.results.insert(resultID)
            }
        }
        return applied
    }

    private func payloadOf<T: Decodable>(_ record: CKRecord, as type: T.Type) throws -> (value: T, data: Data) {
        guard let data = record.encryptedValues["payload"] as? Data else { throw RecordProblem(kind: "invalidRecord") }
        do { return (try DictationLibrarySchema.value(type, from: record), data) }
        catch DictationLibraryError.unsupportedVersion { throw RecordProblem(kind: "unsupportedVersion") }
        catch is DecodingError { throw RecordProblem(kind: "invalidRecord") }
        catch DictationLibraryError.invalidRecord { throw RecordProblem(kind: "invalidRecord") }
    }

    private func indexCapture(_ id: UUID, in partition: URL) {
        let key = partition.lastPathComponent
        guard catalogs[key] != nil, catalogs[key]?.captures[id] == nil else { return }
        let folder = captureFolder(id, in: partition)
        guard FileManager.default.fileExists(atPath: folder.appending(path: "capture.json").path) else { return }
        let ids = { (directory: String) in Set(((try? LibraryFiles.resultFiles(inDirectory: folder.appending(path: directory))) ?? []).compactMap { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) }) }
        catalogs[key]?.insert(id, results: ids("results"), outbox: ids("outbox"), hasOriginal: FileManager.default.fileExists(atPath: folder.appending(path: "original.caf").path))
    }

    private func loadCatalogs() async throws {
        guard !capacity.isMeasured else { return }
        let load = catalogLoad ?? Task { [files] in try await Self.loadCatalogs(files) }
        catalogLoad = load
        let loaded: LoadedCatalogs
        do { loaded = try await load.value } catch {
            if catalogLoad == load { catalogLoad = nil }
            throw error
        }
        guard !capacity.isMeasured else { return }
        catalogs = loaded.catalogs
        capacity.measured(loaded.byteCount)
        catalogLoad = nil
    }

    private func loadedCatalog(_ partition: URL) async throws -> ArchiveCatalog {
        try await loadCatalogs()
        let key = partition.lastPathComponent
        if let catalog = catalogs[key] { return catalog }
        let empty = ArchiveCatalog(generation: UUID(), revision: 0, byteCount: 0, captures: [:])
        catalogs[key] = empty
        return empty
    }

    @concurrent private static func loadCatalogs(_ files: LibraryFiles) async throws -> LoadedCatalogs {
        var catalogs: [String: ArchiveCatalog] = [:]
        var total: Int64 = 0
        let partitions = try FileManager.default.contentsOfDirectory(at: files.root, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        for partition in partitions {
            let catalog = try validCatalog(in: partition) ?? rebuildCatalog(in: partition)
            catalogs[partition.lastPathComponent] = catalog
            total += catalog.byteCount + Int64((try? partition.appending(path: ArchiveCatalog.file).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return LoadedCatalogs(catalogs: catalogs, byteCount: total)
    }

    private static func validCatalog(in partition: URL) -> ArchiveCatalog? {
        guard !FileManager.default.fileExists(atPath: partition.appending(path: ArchiveCatalog.dirtyMarker).path),
              let data = try? Data(contentsOf: partition.appending(path: ArchiveCatalog.file)),
              let catalog = try? PropertyListDecoder().decode(ArchiveCatalog.self, from: data),
              catalog.formatVersion == ArchiveCatalog.formatVersion,
              let state = try? LibraryFiles.read(State.self, at: partition.appending(path: "state.json")),
              state.catalog == catalog.generation else { return nil }
        return catalog
    }

    private static func rebuildCatalog(in partition: URL) throws -> ArchiveCatalog {
        var captures: [UUID: ArchiveCatalog.Entry] = [:]
        var bytes: Int64 = 0
        let stateURL = partition.appending(path: "state.json")
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: partition, includingPropertiesForKeys: Array(keys)) else { throw CocoaError(.fileReadUnknown) }
        var found: [UUID: (capture: Bool, results: Set<UUID>, outbox: Set<UUID>, original: Bool)] = [:]
        let base = partition.standardizedFileURL.pathComponents.count
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: keys)
            guard values.isRegularFile == true else { continue }
            let components = Array(url.standardizedFileURL.pathComponents.dropFirst(base))
            if components == [ArchiveCatalog.file] || components == [ArchiveCatalog.dirtyMarker] || components == ["state.json"] || components.last == stagingOriginal { continue }
            bytes += Int64(values.fileSize ?? 0)
            guard components.count >= 3, components[0] == "captures", let id = UUID(uuidString: components[1]) else { continue }
            var item = found[id] ?? (false, [], [], false)
            switch (components.count, components[2]) {
            case (3, "capture.json"): item.capture = true
            case (3, "original.caf"): item.original = true
            case (4, "results"): if url.pathExtension == "json", let result = UUID(uuidString: url.deletingPathExtension().lastPathComponent) { item.results.insert(result) }
            case (4, "outbox"): if url.pathExtension == "json", let result = UUID(uuidString: url.deletingPathExtension().lastPathComponent) { item.outbox.insert(result) }
            default: break
            }
            found[id] = item
        }
        for (id, item) in found where item.capture {
            captures[id] = ArchiveCatalog.Entry(revision: 1, results: item.results, outbox: item.outbox, hasOriginal: item.original)
        }
        var state = FileManager.default.fileExists(atPath: stateURL.path) ? try LibraryFiles.read(State.self, at: stateURL) : State()
        let catalog = ArchiveCatalog(generation: UUID(), revision: 1, byteCount: 0, captures: captures)
        state.catalog = catalog.generation
        try LibraryFiles.write(state, to: stateURL)
        var stored = catalog
        stored.byteCount = bytes + Int64(try stateURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        try RecordingFileSystem.replaceFile(partition.appending(path: ArchiveCatalog.file), with: encodeCatalog(stored))
        try? RecordingFileSystem.remove(partition.appending(path: ArchiveCatalog.dirtyMarker))
        return stored
    }

    private static func encodeCatalog(_ catalog: ArchiveCatalog) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(catalog)
    }

    private func beginMutation(_ partition: URL) throws {
        let key = partition.lastPathComponent
        let count = mutations[key, default: 0]
        if count == 0 {
            try RecordingFileSystem.createProtectedDirectory(partition)
            try RecordingFileSystem.replaceFile(partition.appending(path: ArchiveCatalog.dirtyMarker), with: Data())
        }
        mutations[key] = count + 1
    }

    private func endMutation(_ partition: URL) {
        let key = partition.lastPathComponent
        let count = mutations[key, default: 1] - 1
        mutations[key] = count == 0 ? nil : count
        guard count == 0, let catalog = catalogs[key] else { return }
        guard (try? capacity.writeBeyondLimit(Self.encodeCatalog(catalog), to: partition.appending(path: ArchiveCatalog.file))) != nil else { return }
        try? RecordingFileSystem.remove(partition.appending(path: ArchiveCatalog.dirtyMarker))
    }

    private func writeState(_ state: State, in partition: URL) throws {
        var state = state
        state.catalog = catalogs[partition.lastPathComponent]?.generation
        try write(state, to: partition.appending(path: "state.json"))
    }

    private func captures(in partition: URL) throws -> [DictationCapture] {
        let directory = partition.appending(path: "captures")
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil && FileManager.default.fileExists(atPath: $0.appending(path: "capture.json").path) }
            .map { try LibraryFiles.read(DictationCapture.self, at: $0.appending(path: "capture.json")) }
    }

    private func results(in folder: URL) throws -> [DictationResultVersion] {
        try (LibraryFiles.results(inDirectory: folder.appending(path: "results")) + LibraryFiles.results(inDirectory: folder.appending(path: "outbox")))
            .sorted { ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString) }
    }

    private func captureFolder(_ id: UUID, in partition: URL) -> URL {
        partition.appending(path: "captures/\(id.uuidString)", directoryHint: .isDirectory)
    }

    private func loadState(_ partition: URL) throws -> State {
        let url = partition.appending(path: "state.json")
        return FileManager.default.fileExists(atPath: url.path) ? try LibraryFiles.read(State.self, at: url) : State()
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        account(try capacity.write(value, to: url), at: url)
    }

    private func write(_ bytes: Data, to url: URL) throws {
        account(try capacity.write(bytes, to: url), at: url)
    }

    private func remove(_ url: URL) throws {
        let bytes = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        try RecordingFileSystem.remove(url)
        capacity.release(bytes)
        account(-bytes, at: url)
    }

    private func account(_ delta: Int64, at url: URL) {
        let components = url.standardizedFileURL.pathComponents
        let base = files.root.standardizedFileURL.pathComponents
        guard components.count > base.count, Array(components.prefix(base.count)) == base else { return }
        catalogs[components[base.count]]?.byteCount += delta
    }

    private func verifiedAccount() async throws -> String {
        guard let account = try await cloud.accountIdentifier() else { throw DictationLibraryError.accountUnavailable }
        return account
    }
}
