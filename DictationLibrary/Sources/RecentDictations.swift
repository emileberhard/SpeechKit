import CryptoKit
import Foundation
import SpeechKit
import notify

public enum DictationRecentSharing: Equatable, Sendable {
    case publisher(groupIdentifier: String, environment: String)
    case reader(groupIdentifier: String, environment: String)

    var groupIdentifier: String {
        switch self { case .publisher(let group, _), .reader(let group, _): group }
    }

    var environment: String {
        switch self { case .publisher(_, let environment), .reader(_, let environment): environment }
    }

    var publishes: Bool {
        if case .publisher = self { true } else { false }
    }
}

public struct RecentDictation: Equatable, Sendable {
    public let captureID: UUID
    public let startedAt: Date
    public let source: String
    public let result: RecentDictationResult?
    public let audio: RecentDictationAudio?
}

public struct RecentDictationResult: Equatable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let text: String
    public let model: String
    public let parentResultID: UUID?
}

public struct RecentDictationAudio: Equatable, Sendable {
    public let byteCount: Int64
    public let sha256: String
}

struct RecentItem: Codable, Equatable, Sendable {
    struct Result: Codable, Equatable, Sendable {
        let id: UUID
        let createdAt: Date
        let text: String
        let model: String
        let parentResultID: UUID?
    }

    struct Audio: Codable, Equatable, Sendable {
        let byteCount: Int64
        let sha256: String
    }

    let captureID: UUID
    let startedAt: Date
    let source: String
    var result: Result?
    var audio: Audio?

    static func precedes(_ lhs: RecentItem, _ rhs: RecentItem) -> Bool {
        (lhs.result?.createdAt ?? lhs.startedAt, lhs.captureID.uuidString) > (rhs.result?.createdAt ?? rhs.startedAt, rhs.captureID.uuidString)
    }

    var value: RecentDictation {
        RecentDictation(captureID: captureID, startedAt: startedAt, source: source,
            result: result.map { RecentDictationResult(id: $0.id, createdAt: $0.createdAt, text: $0.text, model: $0.model, parentResultID: $0.parentResultID) },
            audio: audio.map { RecentDictationAudio(byteCount: $0.byteCount, sha256: $0.sha256) })
    }
}

struct RecentManifest: Codable, Equatable {
    var formatVersion = 1
    var items: [RecentItem] = []
}

struct RecentState: Codable, Equatable {
    struct Off: Codable, Equatable {
        let at: Date
        var confirmedOffAt: Date?
    }

    struct Reservation: Codable, Equatable {
        let id: UUID
        let captureID: UUID
        let byteCount: Int64
        let createdAt: Date
    }

    var formatVersion = 1
    var generation = UUID()
    var off: Off?
    var retiredBefore: Date?
    var retired: [UUID: Date] = [:]
    var retiredAudio: [UUID: Date] = [:]
    var reservations: [Reservation] = []
}

struct RecentGroup: Sendable {
    struct Reservation: Sendable {
        let value: RecentState.Reservation
        let generation: UUID
        let audio: RecentItem.Audio
    }

    static let itemLimit = 32
    static let manifestByteLimit: Int64 = 1 << 20
    static let byteLimit: Int64 = 64 << 20
    static let textHeadroom = 2 * manifestByteLimit
    static let retention: TimeInterval = 7 * 86_400
    static let staleReservation: TimeInterval = 600

    let sharing: DictationRecentSharing
    let root: URL
    let environmentRoot: URL
    let notificationName: String

    init?(_ sharing: DictationRecentSharing, container: URL?) {
        guard !sharing.groupIdentifier.isEmpty, !sharing.environment.isEmpty,
              let container = container ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: sharing.groupIdentifier) else { return nil }
        self.sharing = sharing
        root = container.appending(path: "Library/Application Support/SpeechKit/RecentDictations", directoryHint: .isDirectory)
        let environment = LibraryFiles.hash(Data(sharing.environment.utf8))
        environmentRoot = root.appending(path: "environment-\(environment.prefix(32))", directoryHint: .isDirectory)
        notificationName = "\(sharing.groupIdentifier).speechkit.recent.\(environment.prefix(16))"
    }

    func partition(_ account: String) -> URL {
        environmentRoot.appending(path: LibraryFiles.hash(Data(account.utf8)), directoryHint: .isDirectory)
    }

    func notify() {
        notify_post(notificationName)
    }

    func withLock<T>(_ body: () throws -> T) throws -> T {
        try RecordingFileSystem.prepareStoreDirectory(root)
        let descriptor = try root.appending(path: ".lock").withUnsafeFileSystemRepresentation { path in
            guard let path else { throw CocoaError(.fileNoSuchFile) }
            let descriptor = Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC, mode_t(0o600))
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return descriptor
        }
        defer { Darwin.close(descriptor) }
        let lock: @convention(c) (Int32, Int32) -> Int32 = flock
        while lock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        defer { _ = lock(descriptor, LOCK_UN) }
        return try body()
    }

    static func manifest(in partition: URL) throws -> RecentManifest {
        let url = partition.appending(path: "manifest.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return RecentManifest() }
        let manifest = try LibraryFiles.read(RecentManifest.self, at: url)
        guard manifest.formatVersion == 1 else { throw DictationLibraryError.unsupportedVersion(manifest.formatVersion) }
        return manifest
    }

    static func state(in partition: URL) throws -> RecentState {
        let url = partition.appending(path: "state.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return RecentState() }
        let state = try LibraryFiles.read(RecentState.self, at: url)
        guard state.formatVersion == 1 else { throw DictationLibraryError.unsupportedVersion(state.formatVersion) }
        return state
    }

    private func write(_ manifest: RecentManifest, in partition: URL) throws {
        try LibraryFiles.write(manifest, to: partition.appending(path: "manifest.json"))
    }

    private func write(_ state: RecentState, in partition: URL) throws {
        var state = state
        if state.retired.count + state.retiredAudio.count > 512 {
            let removed = (Array(state.retired.values) + Array(state.retiredAudio.values)).sorted(by: >)[256]
            state.retiredBefore = max(state.retiredBefore ?? removed, removed.addingTimeInterval(0.001))
            state.retired = state.retired.filter { $0.value > removed }
            state.retiredAudio = state.retiredAudio.filter { $0.value > removed }
        }
        try LibraryFiles.write(state, to: partition.appending(path: "state.json"))
    }

    private static func audioURL(_ id: UUID, in partition: URL) -> URL {
        partition.appending(path: "audio/\(id.uuidString).caf")
    }

    func stagingURL(_ reservation: Reservation, account: String) -> URL {
        partition(account).appending(path: "staging/\(reservation.value.id.uuidString).part")
    }

    func maintain(account: String?, now: Date) throws -> Bool {
        try withLock {
            var changed = false
            if FileManager.default.fileExists(atPath: environmentRoot.path) {
                let own = account.map { partition($0).lastPathComponent }
                for name in try FileManager.default.contentsOfDirectory(atPath: environmentRoot.path) where name != own {
                    try RecordingFileSystem.remove(environmentRoot.appending(path: name, directoryHint: .isDirectory))
                    changed = true
                }
            }
            guard let account else { return changed }
            let partition = partition(account)
            guard FileManager.default.fileExists(atPath: partition.path) else { return changed }
            var state = try Self.state(in: partition)
            var manifest = try Self.manifest(in: partition)
            let cutoff = now.addingTimeInterval(-Self.retention)
            let expired = manifest.items.filter { $0.startedAt < cutoff }
            if !expired.isEmpty {
                manifest.items.removeAll { $0.startedAt < cutoff }
                try write(manifest, in: partition)
                for item in expired where item.audio != nil { try RecordingFileSystem.remove(Self.audioURL(item.captureID, in: partition)) }
                changed = true
            }
            let referenced = Set(manifest.items.compactMap { $0.audio == nil ? nil : "\($0.captureID.uuidString).caf" })
            let audio = partition.appending(path: "audio")
            if FileManager.default.fileExists(atPath: audio.path) {
                for name in try FileManager.default.contentsOfDirectory(atPath: audio.path) where !referenced.contains(name) {
                    try RecordingFileSystem.remove(audio.appending(path: name))
                    changed = true
                }
            }
            let live = state.reservations.filter { $0.createdAt <= now && $0.createdAt > now.addingTimeInterval(-Self.staleReservation) }
            let staging = partition.appending(path: "staging")
            if FileManager.default.fileExists(atPath: staging.path) {
                let kept = Set(live.map { "\($0.id.uuidString).part" })
                for name in try FileManager.default.contentsOfDirectory(atPath: staging.path) where !kept.contains(name) {
                    try RecordingFileSystem.remove(staging.appending(path: name))
                    changed = true
                }
            }
            var next = state
            next.reservations = live
            next.retired = state.retired.filter { $0.value >= cutoff }
            next.retiredAudio = state.retiredAudio.filter { $0.value >= cutoff }
            if next.reservations != state.reservations || changed { next.generation = UUID() }
            if next != state {
                state = next
                try write(state, in: partition)
                changed = true
            }
            return changed
        }
    }

    @discardableResult func purge(account: String, explicitOff: Bool, now: Date) throws -> Bool {
        try withLock {
            let partition = partition(account)
            var state = try Self.state(in: partition)
            let contents = ["manifest.json", "audio", "staging"].map { partition.appending(path: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
            let marksOff = explicitOff && state.off == nil
            guard !contents.isEmpty || marksOff || !state.reservations.isEmpty else { return false }
            for url in contents { try RecordingFileSystem.remove(url) }
            state.generation = UUID()
            state.reservations = []
            state.retiredBefore = max(state.retiredBefore ?? now, now)
            if marksOff { state.off = .init(at: now, confirmedOffAt: nil) }
            try RecordingFileSystem.createProtectedDirectory(partition)
            try write(state, in: partition)
            return true
        }
    }

    func enable(account: String, now: Date) throws {
        try withLock {
            let partition = partition(account)
            var state = try Self.state(in: partition)
            guard state.off != nil else { return }
            state.off = nil
            state.retiredBefore = max(state.retiredBefore ?? now, now)
            try write(state, in: partition)
        }
    }

    func confirmOff(account: String, now: Date) throws {
        try withLock {
            let partition = partition(account)
            var state = try Self.state(in: partition)
            guard state.off != nil, state.off?.confirmedOffAt == nil else { return }
            state.off?.confirmedOffAt = now
            state.retiredBefore = max(state.retiredBefore ?? now, now)
            try write(state, in: partition)
        }
    }

    func clearConfirmedOff(account: String, fetchedAt: Date) throws -> Bool {
        try withLock {
            let partition = partition(account)
            var state = try Self.state(in: partition)
            guard let confirmed = state.off?.confirmedOffAt, fetchedAt > confirmed else { return false }
            state.off = nil
            state.retiredBefore = max(state.retiredBefore ?? fetchedAt, fetchedAt)
            try write(state, in: partition)
            return true
        }
    }

    enum Prepared {
        case blocked
        case committed(textChanged: Bool, reservation: Reservation?)
    }

    func prepare(_ candidate: RecentItem, account: String, now: Date) throws -> Prepared {
        try withLock {
            let partition = partition(account)
            var state = try Self.state(in: partition)
            guard state.off == nil else { return .blocked }
            let cutoff = now.addingTimeInterval(-Self.retention)
            guard state.retired[candidate.captureID] == nil, candidate.startedAt >= cutoff,
                  state.retiredBefore.map({ candidate.startedAt >= $0 }) ?? true else { return .committed(textChanged: false, reservation: nil) }
            var manifest = try Self.manifest(in: partition)
            let existing = manifest.items.first { $0.captureID == candidate.captureID }
            var merged = existing ?? RecentItem(captureID: candidate.captureID, startedAt: candidate.startedAt, source: candidate.source, result: nil, audio: nil)
            if let result = candidate.result { merged.result = result }
            guard merged.result != nil || (candidate.audio?.byteCount ?? Self.byteLimit) <= Self.byteLimit / 2 else { return .blocked }
            if let audio = candidate.audio { merged.audio = audio }
            let size = Int64(try LibraryFiles.encode(RecentManifest(items: [merged])).count)
            guard size <= Self.manifestByteLimit else {
                throw DictationLibraryError.capacityExceeded(limit: Self.manifestByteLimit, used: size)
            }
            merged.audio = existing?.audio
            var unlink: [UUID] = []
            var freed: Int64 = 0
            var stateChanged = false
            if merged != existing {
                manifest.items.removeAll { $0.captureID == merged.captureID }
                manifest.items.append(merged)
                manifest.items.sort(by: RecentItem.precedes)
                while try manifest.items.count > Self.itemLimit || Int64(LibraryFiles.encode(manifest).count) > Self.manifestByteLimit {
                    let dropped = manifest.items.removeLast()
                    state.retired[dropped.captureID] = dropped.startedAt
                    if let audio = dropped.audio { unlink.append(dropped.captureID); freed += audio.byteCount }
                    stateChanged = true
                }
                guard manifest.items.contains(where: { $0.captureID == merged.captureID }) else {
                    try commit(manifest, state: stateChanged ? state : nil, unlinking: unlink, in: partition)
                    return .committed(textChanged: false, reservation: nil)
                }
            }
            var reservation: Reservation?
            if let audio = candidate.audio, existing?.audio != audio, state.retiredAudio[candidate.captureID] == nil, audio.byteCount <= Self.byteLimit / 2 {
                let required = audio.byteCount + Self.textHeadroom
                var used = try Self.usedBytes(root) - freed + state.reservations.reduce(0) { $0 + $1.byteCount }
                for evicted in manifest.items.reversed() where used + required > Self.byteLimit && evicted.audio != nil && RecentItem.precedes(merged, evicted) {
                    guard let index = manifest.items.firstIndex(where: { $0.captureID == evicted.captureID }) else { continue }
                    manifest.items[index].audio = nil
                    state.retiredAudio[evicted.captureID] = evicted.startedAt
                    unlink.append(evicted.captureID)
                    used -= evicted.audio?.byteCount ?? 0
                    stateChanged = true
                }
                if used + required <= Self.byteLimit {
                    let value = RecentState.Reservation(id: UUID(), captureID: candidate.captureID, byteCount: audio.byteCount, createdAt: now)
                    state.reservations.append(value)
                    stateChanged = true
                    reservation = Reservation(value: value, generation: state.generation, audio: audio)
                }
            }
            let textChanged = merged != existing
            if textChanged || !unlink.isEmpty || stateChanged {
                try commit(textChanged || !unlink.isEmpty ? manifest : nil, state: stateChanged ? state : nil, unlinking: unlink, in: partition)
            }
            return .committed(textChanged: textChanged, reservation: reservation)
        }
    }

    private func commit(_ manifest: RecentManifest?, state: RecentState?, unlinking: [UUID], in partition: URL) throws {
        try RecordingFileSystem.createProtectedDirectory(partition)
        if let manifest { try write(manifest, in: partition) }
        for id in unlinking { try RecordingFileSystem.remove(Self.audioURL(id, in: partition)) }
        if let state { try write(state, in: partition) }
    }

    func install(_ reservation: Reservation, staged: URL, account: String) throws -> Bool {
        try withLock {
            let partition = partition(account)
            var state = try Self.state(in: partition)
            let live = state.off == nil && state.generation == reservation.generation && state.reservations.contains { $0.id == reservation.value.id }
            var manifest = try Self.manifest(in: partition)
            state.reservations.removeAll { $0.id == reservation.value.id }
            guard live, let index = manifest.items.firstIndex(where: { $0.captureID == reservation.value.captureID }) else {
                try RecordingFileSystem.remove(staged)
                if FileManager.default.fileExists(atPath: partition.path) { try write(state, in: partition) }
                return false
            }
            manifest.items[index].audio = reservation.audio
            guard try LibraryFiles.encode(manifest).count <= Self.manifestByteLimit else {
                try RecordingFileSystem.remove(staged)
                try write(state, in: partition)
                return false
            }
            let destination = Self.audioURL(reservation.value.captureID, in: partition)
            try RecordingFileSystem.createProtectedDirectory(destination.deletingLastPathComponent())
            try staged.withUnsafeFileSystemRepresentation { source in
                try destination.withUnsafeFileSystemRepresentation { target in
                    guard let source, let target, Darwin.rename(source, target) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                }
            }
            try write(manifest, in: partition)
            try write(state, in: partition)
            return true
        }
    }

    func release(_ reservation: Reservation, account: String) throws {
        try withLock {
            let partition = partition(account)
            var state = try Self.state(in: partition)
            guard state.reservations.contains(where: { $0.id == reservation.value.id }) else { return }
            state.reservations.removeAll { $0.id == reservation.value.id }
            try write(state, in: partition)
        }
    }

    @concurrent static func stage(_ original: URL, to staging: URL, audio: RecentItem.Audio) async throws {
        try RecordingFileSystem.createProtectedDirectory(staging.deletingLastPathComponent())
        try RecordingFileSystem.remove(staging)
        try FileManager.default.copyItem(at: original, to: staging)
        let size = Int64(try staging.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1)
        let hash = try LibraryFiles.hashFile(staging)
        guard size == audio.byteCount, hash == audio.sha256 else {
            try RecordingFileSystem.remove(staging)
            throw DictationLibraryError.contentConflict(original.deletingLastPathComponent().lastPathComponent)
        }
    }

    @concurrent static func items(in partition: URL, now: Date) async throws -> [RecentItem] {
        let cutoff = now.addingTimeInterval(-retention)
        return try manifest(in: partition).items.filter { $0.startedAt >= cutoff }.sorted(by: RecentItem.precedes)
    }

    @concurrent static func copyOriginal(_ item: RecentItem, in partition: URL, to destination: URL) async throws -> Bool {
        guard let audio = item.audio else { return false }
        let source = audioURL(item.captureID, in: partition)
        let input = try source.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { throw CocoaError(.fileNoSuchFile) }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard input >= 0 else {
            if errno == ENOENT { return false }
            throw DictationLibraryError.invalidRecord(source.lastPathComponent)
        }
        let handle = FileHandle(fileDescriptor: input, closeOnDealloc: true)
        var status = stat()
        guard fstat(input, &status) == 0, status.st_mode & S_IFMT == S_IFREG, Int64(status.st_size) == audio.byteCount else {
            throw DictationLibraryError.contentConflict(item.captureID.uuidString)
        }
        try RecordingFileSystem.remove(destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        do {
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            var hash = SHA256()
            var copied: Int64 = 0
            while let bytes = try handle.read(upToCount: 1_048_576), !bytes.isEmpty {
                hash.update(data: bytes)
                try output.write(contentsOf: bytes)
                copied += Int64(bytes.count)
            }
            guard copied == audio.byteCount, LibraryFiles.hex(hash.finalize()) == audio.sha256 else { throw DictationLibraryError.contentConflict(item.captureID.uuidString) }
            try output.synchronize()
        } catch {
            try? RecordingFileSystem.remove(destination)
            throw error
        }
        return true
    }

    private static func usedBytes(_ root: URL) throws -> Int64 {
        try LibraryFiles(root: root).usedBytes()
    }
}

final class RecentSignal: Sendable {
    private let token: Int32

    init?(name: String, handler: @escaping @Sendable () -> Void) {
        var token: Int32 = 0
        guard notify_register_dispatch(name, &token, DispatchQueue.global(qos: .userInitiated), { _ in handler() }) == NOTIFY_STATUS_OK else { return nil }
        self.token = token
    }

    deinit {
        notify_cancel(token)
    }
}
