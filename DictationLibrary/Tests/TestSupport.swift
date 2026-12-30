import AVFAudio
import CloudKit
import Foundation
import Synchronization
@testable import DictationLibrary

actor FakeCloud: LibraryCloud {
    private(set) var account: String?
    private(set) var profileValue: DictationProfile?
    private(set) var records: [String: CKRecord] = [:]
    private var log: [String] = []
    private var chunks: [String: Data] = [:]
    private(set) var createCount = 0
    private(set) var createAttempts: [String] = []
    private(set) var chunkFetches = 0
    private(set) var assetBytesDelivered = 0
    private(set) var requestedKeys: [[String]] = []
    private(set) var fetchedRecordNames: [[String]] = []
    private var profileFailure = false
    private var holdProfileRead = false
    private var heldProfileRead: CheckedContinuation<Void, Never>?
    private var profileReadStarted: CheckedContinuation<Void, Never>?
    private var zoneMissing = false
    private var corruptChunks = false
    private var failAfterSavingRecord: String?
    private var missingCheckFails = false
    private var createFailure: CKError?
    private var accountFailure: CKError?
    private var recordFailures: [String: CKError] = [:]
    private var heldNames: Set<String> = []
    private let held = AsyncStream<String>.makeStream()
    private var heldCreates: [String: CheckedContinuation<Void, Never>] = [:]
    private var chunkFetchesHeldUntil = 0
    private var heldChunkFetches: [CheckedContinuation<Void, Never>] = []
    let pageSize = 2

    init(account: String? = "account-a", profile: DictationProfile? = nil) {
        self.account = account
        profileValue = profile
    }

    func failCreates(_ error: CKError?) { createFailure = error }
    func failCreate(named name: String, with error: CKError?) { recordFailures[name] = error }
    func createdNames() -> [String] { log }

    func setAccount(_ value: String?) { account = value }
    func failAccount(_ error: CKError?) { accountFailure = error }
    func modifyRecord(_ record: CKRecord) { records[record.recordID.recordName] = record; log.append(record.recordID.recordName) }
    func setProfile(_ value: DictationProfile?) { profileValue = value }
    func failProfile(_ value: Bool) { profileFailure = value }
    func deleteZone() { zoneMissing = true; records = [:]; log = [] }
    func corrupt(_ value: Bool) { corruptChunks = value }
    func failAfterSavingRecord(named name: String) { failAfterSavingRecord = name }
    func replaceRecord(_ record: CKRecord) { records[record.recordID.recordName] = record }

    func record(named name: String) async throws -> CKRecord? { records[name] }
    func save(_ record: CKRecord) async throws { replaceRecord(record) }

    func accountIdentifier() async throws -> String? {
        if let accountFailure { throw accountFailure }
        return account
    }

    func profile() async throws -> DictationProfile? {
        if profileFailure { throw CKError(.networkUnavailable) }
        let value = profileValue
        if holdProfileRead {
            holdProfileRead = false
            await withCheckedContinuation { heldProfileRead = $0; profileReadStarted?.resume(); profileReadStarted = nil }
        }
        return value
    }

    func holdNextProfileRead() { holdProfileRead = true }
    func waitUntilProfileReadHeld() async {
        if heldProfileRead != nil { return }
        await withCheckedContinuation { profileReadStarted = $0 }
    }
    func releaseProfileRead() { heldProfileRead?.resume(); heldProfileRead = nil }

    func holdCreate(named name: String) { heldNames.insert(name) }
    func waitUntilCreateHeld(named name: String? = nil) async throws {
        if name.map({ heldCreates[$0] != nil }) ?? !heldCreates.isEmpty { return }
        let stream = held.stream
        try await TestSupport.bounded {
            for await created in stream where name == nil || name == created {
                if await self.heldCreates[created] != nil { return }
            }
        }
    }
    func releaseCreate(named name: String? = nil) {
        for held in name.map({ [$0] }) ?? Array(heldCreates.keys) { heldCreates.removeValue(forKey: held)?.resume() }
    }

    func saveProfile(_ profile: DictationProfile) async throws { profileValue = profile }

    func create(_ records: [CKRecord]) async throws {
        let names = records.map(\.recordID.recordName)
        for name in names where heldNames.remove(name) != nil {
            await withCheckedContinuation {
                heldCreates[name] = $0
                held.continuation.yield(name)
            }
        }
        createCount += 1
        createAttempts += names
        if let failure = createFailure ?? names.compactMap({ recordFailures[$0] }).first { throw failure }
        let present = records.filter { self.records[$0.recordID.recordName] != nil }
        if !present.isEmpty {
            guard records.count == 1, let name = names.first else { throw CKError(.serverRecordChanged) }
            guard self.records[name]?.encryptedValues["contentHash"] as? String == records[0].encryptedValues["contentHash"] as? String else {
                throw DictationLibraryError.contentConflict(name)
            }
            return
        }
        for record in records {
            let name = record.recordID.recordName
            if let asset = record[DictationLibrarySchema.originalAssetKey] as? CKAsset, let url = asset.fileURL {
                chunks[name] = try Data(contentsOf: url)
            }
            self.records[name] = record
            log.append(name)
        }
        if let failAfterSavingRecord, names.contains(failAfterSavingRecord) {
            self.failAfterSavingRecord = nil
            throw CKError(.networkUnavailable)
        }
    }

    func missing(_ ids: [CKRecord.ID]) async throws -> Set<CKRecord.ID> {
        if missingCheckFails { throw CKError(.serviceUnavailable) }
        return Set(ids.filter { records[$0.recordName] == nil })
    }
    func failMissingCheck(_ value: Bool) { missingCheckFails = value }
    func removeRecord(named name: String) { records[name] = nil }
    func hideFromChanges(_ name: String) { log.removeAll { $0 == name } }

    func changes(since token: Data?, desiredKeys: [String]) async throws -> LibraryCloudPage {
        requestedKeys.append(desiredKeys)
        if zoneMissing { throw LibraryCloudError.zoneMissing }
        let start = token.flatMap { String(data: $0, encoding: .utf8) }.flatMap(Int.init) ?? 0
        let end = min(log.count, start + pageSize)
        let page = log[start..<end].map { project(records[$0]!, desiredKeys: desiredKeys) }
        return LibraryCloudPage(records: page, deletedCount: 0, token: Data(String(end).utf8), moreComing: end < log.count)
    }

    func records(_ ids: [CKRecord.ID], desiredKeys: [String]) async throws -> [CKRecord.ID: CKRecord] {
        fetchedRecordNames.append(ids.map(\.recordName))
        var found: [CKRecord.ID: CKRecord] = [:]
        for id in ids { if let source = records[id.recordName] { found[id] = project(source, desiredKeys: desiredKeys) } }
        return found
    }

    private func project(_ source: CKRecord, desiredKeys: [String]) -> CKRecord {
        let projected = CKRecord(recordType: source.recordType, recordID: source.recordID)
        for key in desiredKeys {
            if key == DictationLibrarySchema.originalAssetKey, source[key] != nil {
                assetBytesDelivered += chunks[source.recordID.recordName]?.count ?? 0
            } else if let value = source.encryptedValues[key] {
                projected.encryptedValues[key] = value
            }
        }
        return projected
    }

    func holdChunkFetches(untilConcurrent count: Int) { chunkFetchesHeldUntil = count }
    func releaseChunkFetches() {
        chunkFetchesHeldUntil = 0
        for held in heldChunkFetches { held.resume() }
        heldChunkFetches = []
    }

    func originalChunk(_ id: CKRecord.ID) async throws -> Data {
        chunkFetches += 1
        if heldChunkFetches.count + 1 < chunkFetchesHeldUntil {
            await withCheckedContinuation { heldChunkFetches.append($0) }
        } else {
            releaseChunkFetches()
        }
        guard var data = chunks[id.recordName] else { throw DictationLibraryError.invalidRecord(id.recordName) }
        if corruptChunks, !data.isEmpty { data[0] ^= 0xFF }
        return data
    }

    func resultRecordNames() -> [String] { records.keys.filter { $0.hasPrefix("result-") }.sorted() }
    func payload(named name: String) -> Data? { records[name]?.encryptedValues[DictationLibrarySchema.payloadKey] as? Data }
}

enum TestSupport {
    static let profile = DictationProfile(archiveEnabled: true, preferredModel: "model-a", languages: ["sv", "en"], dictionary: ["Example"], cleanupEnabled: true, outputLanguage: nil, thinkingLevel: "low")

    static func capabilities() throws -> DictationCapabilities {
        try DictationCapabilities(models: ["model-a", "model-b"], fallbackModel: "model-b", supportsCleanup: true)
    }

    static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "dictation-library-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func store(_ directory: URL, cloud: any LibraryCloud, capacity: Int64 = 256 * 1_024 * 1_024, chunkBytes: Int = 16 * 1_024, schedule: PublicationSchedule? = nil, resultWindow: Duration = .zero, textWindow: Duration = .seconds(5)) throws -> DictationLibraryStore {
        try DictationLibraryStore(directory: directory, source: "test", capacityBytes: capacity, cloud: cloud, chunkBytes: chunkBytes, schedule: schedule, resultWindow: resultWindow, textWindow: textWindow)
    }

    static func archive(_ directory: URL, cloud: FakeCloud, capacity: Int64 = 256 * 1_024 * 1_024) throws -> DictationArchive {
        try DictationArchive(directory: directory, capacityBytes: capacity, cloud: cloud, chunkBytes: 16 * 1_024)
    }

    static func buffer(seconds: Double, sampleRate: Double = 44_100, seed: Int = 0) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let frames = AVAudioFrameCount(seconds * sampleRate)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for index in 0..<Int(frames) {
            let noise = Float((index &* 1_103_515_245 &+ seed &+ 12_345) & 0xFFFF) / 65_535 * 0.4 - 0.2
            buffer.floatChannelData![0][index] = 0.4 * sin(Float(index + seed) * 0.05) + noise
        }
        return buffer
    }

    static func capture(store: DictationLibraryStore, plan: DictationPlan, seconds: Double = 3) async throws -> DictationCapture {
        let writer = try await store.beginCapture(plan: plan)
        let audio = buffer(seconds: seconds)
        try writer.configure(format: audio.format)
        writer.append(audio)
        return try await writer.finish()
    }

    static func verifiedStore(_ directory: URL, cloud: FakeCloud, capacity: Int64 = 256 * 1_024 * 1_024) async throws -> DictationLibraryStore {
        let store = try store(directory, cloud: cloud, capacity: capacity)
        _ = try await store.refresh()
        return store
    }

    static func addingUnknownField(to url: URL) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        object["fieldFromNewerBuild"] = "kept"
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: url, options: .atomic)
        return data
    }

    static func result(for capture: DictationCapture, text: String = "hello", kind: DictationResultKind = .providerOutput, id: UUID = UUID()) -> DictationResultVersion {
        DictationResultVersion(id: id, captureID: capture.id, createdAt: Date(timeIntervalSince1970: 1_800_000_000), kind: kind, text: text, model: "model-a", contextWasUsed: false, parentResultID: nil, plan: capture.plan)
    }

    static func result(for writer: DictationCaptureWriter, text: String, delivery: DictationResultDelivery?, kind: DictationResultKind = .providerOutput, parent: UUID? = nil) -> DictationResultVersion {
        DictationResultVersion(id: UUID(), captureID: writer.id, createdAt: .now, kind: kind, text: text, model: "model-a", contextWasUsed: false, parentResultID: parent, plan: writer.plan, delivery: delivery)
    }

    static func recording(_ store: DictationLibraryStore, seconds: Double = 3) async throws -> DictationCaptureWriter {
        let writer = try await store.beginCapture(plan: store.makePlan(context: .chat, capabilities: capabilities()))
        let audio = buffer(seconds: seconds)
        try writer.configure(format: audio.format)
        writer.append(audio)
        return writer
    }

    struct TimedOut: Error {}

    static func bounded<T: Sendable>(_ seconds: Double = 10, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); throw TimedOut() }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    static func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while try await !condition() {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

final class ManualSleeper: Sendable {
    private let state = Mutex<(requests: [Duration], pending: [AsyncStream<Void>.Continuation])>(([], []))

    var requests: [Duration] { state.withLock { $0.requests } }

    func sleep(_ delay: Duration) async throws {
        let gate = AsyncStream<Void>.makeStream()
        state.withLock {
            $0.requests.append(delay)
            $0.pending.append(gate.continuation)
        }
        for await _ in gate.stream {}
        try Task.checkCancellation()
    }

    func releaseAll() {
        let pending = state.withLock { state in
            defer { state.pending.removeAll() }
            return state.pending
        }
        for gate in pending { gate.finish() }
    }

    func waitForRequests(_ count: Int) async throws -> [Duration] {
        try await TestSupport.eventually { requests.count >= count }
        return requests
    }
}
