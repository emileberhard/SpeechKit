import CloudKit
import Foundation
import Security

package protocol LibraryRecordCloud: Sendable {
    func accountIdentifier() async throws -> String?
    func record(named name: String) async throws -> CKRecord?
    func save(_ record: CKRecord) async throws
}

protocol LibraryCloud: Sendable {
    func accountIdentifier() async throws -> String?
    func profile() async throws -> DictationProfile?
    func saveProfile(_ profile: DictationProfile) async throws
    func create(_ records: [CKRecord]) async throws
    func missing(_ ids: [CKRecord.ID]) async throws -> Set<CKRecord.ID>
    func records(_ ids: [CKRecord.ID], desiredKeys: [String]) async throws -> [CKRecord.ID: CKRecord]
    func changes(since token: Data?, desiredKeys: [String]) async throws -> LibraryCloudPage
    func originalChunk(_ id: CKRecord.ID) async throws -> Data
}

struct LibraryCloudPage: Sendable {
    let records: [CKRecord]
    let deletedCount: Int
    let token: Data
    let moreComing: Bool
}

enum LibraryCloudError: Error, Equatable, Sendable {
    case zoneMissing
    case tokenExpired
}

public enum DictationLibrarySchema {
    public static let zoneName = "TranscriptionHistory"
    public static let profileRecordType = "DictationProfile"
    public static let profileRecordName = "dictation-profile-v1"
    public static let captureRecordType = "DictationCapture"
    public static let resultRecordType = "DictationResultVersion"
    public static let chunkRecordType = "DictationOriginalChunk"
    public static let originalAssetKey = "asset"
    public static let metadataKeys = [payloadKey, contentHashKey]
    package static let voiceRecordType = "DictationVoice"
    package static let voiceRecordName = "dictation-voice-v1"
    package static let voiceKey = "voice"
    static let zone = CKRecordZone.ID(zoneName: zoneName)
    static let chunkBytes = 8 * 1_024 * 1_024
    static let bundledOriginalBytes: Int64 = 1_024 * 1_024

    public static let payloadKey = "payload"
    public static let contentHashKey = "contentHash"

    public static func schemaBootstrapRecords(assetDirectory: URL) throws -> [CKRecord] {
        let token = UUID().uuidString
        let asset = assetDirectory.appending(path: "schema-bootstrap-\(token).bin")
        try Data("bootstrap".utf8).write(to: asset)
        return [profileRecordType, captureRecordType, resultRecordType, chunkRecordType].map { type in
            let payload = Data("schema bootstrap".utf8)
            let record = record(type: type, name: "schema-bootstrap-\(token)-\(type)", payload: payload, hash: LibraryFiles.hash(payload))
            if type == chunkRecordType { record[originalAssetKey] = CKAsset(fileURL: asset) }
            return record
        } + [voiceRecord(name: "schema-bootstrap-\(token)-\(voiceRecordType)", voice: Data("schema bootstrap".utf8))]
    }

    package static func voiceRecord(name: String = voiceRecordName, voice: Data) -> CKRecord {
        let record = CKRecord(recordType: voiceRecordType, recordID: recordID(name))
        record.encryptedValues[voiceKey] = voice
        return record
    }

    package static func cloud(containerIdentifier: String) throws -> any LibraryRecordCloud {
        try CloudKitLibraryCloud.boundedRecords(containerIdentifier: containerIdentifier)
    }

    static func recordID(_ name: String) -> CKRecord.ID { CKRecord.ID(recordName: name, zoneID: zone) }

    static func captureRecord(_ id: UUID, payload: Data) -> CKRecord {
        record(type: captureRecordType, name: captureName(id), payload: payload, hash: LibraryFiles.hash(payload))
    }

    static func resultRecord(_ id: UUID, payload: Data) -> CKRecord {
        record(type: resultRecordType, name: resultName(id), payload: payload, hash: LibraryFiles.hash(payload))
    }

    static func chunkRecord(_ id: UUID, index: Int, file: URL, hash: String) -> CKRecord {
        let record = record(type: chunkRecordType, name: chunkName(id, index: index), payload: Data(), hash: hash)
        record[originalAssetKey] = CKAsset(fileURL: file)
        return record
    }

    static func record(type: String, name: String, payload: Data, hash: String) -> CKRecord {
        let record = CKRecord(recordType: type, recordID: recordID(name))
        record.encryptedValues[payloadKey] = payload
        record.encryptedValues[contentHashKey] = hash
        return record
    }

    static func value<T: Decodable>(_ type: T.Type, from record: CKRecord) throws -> T {
        guard record.recordID.zoneID == zone, let payload = record.encryptedValues[payloadKey] as? Data,
              record.encryptedValues[contentHashKey] as? String == LibraryFiles.hash(payload) else {
            throw DictationLibraryError.invalidRecord(record.recordID.recordName)
        }
        return try LibraryFiles.decode(type, from: payload)
    }

    static func captureName(_ id: UUID) -> String { "capture-\(id.uuidString)" }
    static func resultName(_ id: UUID) -> String { "result-\(id.uuidString)" }
    static func chunkName(_ id: UUID, index: Int) -> String { "original-\(id.uuidString)-\(index)" }
}

struct CloudKitLibraryCloud: LibraryCloud, LibraryRecordCloud {
    static let recordsPerRequest = 200

    private let containerIdentifier: String

    static func bounded(containerIdentifier: String) throws -> BoundedCloud {
        BoundedCloud(cloud: try CloudKitLibraryCloud(containerIdentifier: containerIdentifier))
    }

    static func boundedRecords(containerIdentifier: String) throws -> BoundedRecordCloud {
        BoundedRecordCloud(cloud: try CloudKitLibraryCloud(containerIdentifier: containerIdentifier))
    }

    private init(containerIdentifier: String) throws {
        guard !containerIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DictationLibraryError.invalidConfiguration
        }
        self.containerIdentifier = containerIdentifier
    }

    private var container: CKContainer {
        get throws {
            #if os(macOS)
            guard let task = SecTaskCreateFromSelf(nil),
                  let containers = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil) as? [String],
                  containers.contains(containerIdentifier) else { throw DictationLibraryError.accountUnavailable }
            #endif
            return CKContainer(identifier: containerIdentifier)
        }
    }

    private var database: CKDatabase { get throws { try container.privateCloudDatabase } }

    private func configured<T: Sendable>(bytes: Int64 = 0, _ body: @Sendable (CKDatabase) async throws -> T) async throws -> T {
        let configuration = CKOperation.Configuration()
        configuration.qualityOfService = .userInitiated
        configuration.timeoutIntervalForResource = BoundedCloud.limit(bytes: bytes) / .seconds(1)
        do { return try await database.configuredWith(configuration: configuration, body: body) }
        catch let error as CKError where error.code == .operationCancelled && Task.isCancelled { throw CancellationError() }
    }

    private func fetch<T: Sendable>(_ body: @Sendable (CKDatabase) async throws -> T) async throws -> T {
        try await CloudKitRetry().run { try await configured(body) }
    }

    func accountIdentifier() async throws -> String? {
        switch try await CloudKitRetry().run({ try await container.accountStatus() }) {
        case .available: return try await CloudKitRetry().run { try await container.userRecordID().recordName }
        case .noAccount, .restricted: return nil
        default: throw DictationLibraryError.accountUnavailable
        }
    }

    func record(named name: String) async throws -> CKRecord? {
        do { return try await fetch { try await $0.record(for: DictationLibrarySchema.recordID(name)) } }
        catch let error as CKError where error.code == .unknownItem || error.code == .zoneNotFound { return nil }
    }

    func save(_ record: CKRecord) async throws {
        _ = try await configured { try await $0.modifyRecords(saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true).saveResults[record.recordID]?.get() }
    }

    func profile() async throws -> DictationProfile? {
        guard let record = try await record(named: DictationLibrarySchema.profileRecordName) else { return nil }
        var profile = try DictationLibrarySchema.value(DictationProfile.self, from: record)
        let vocabularyKeys = ["text", "normalizedText", "createdAt", "modifiedAt", "isDeleted"]
        var cursor: CKQueryOperation.Cursor?
        var terms: [(Date, String, String)] = []
        repeat {
            let page: (matchResults: [(CKRecord.ID, Result<CKRecord, any Error>)], queryCursor: CKQueryOperation.Cursor?)
            let currentCursor = cursor
            page = try await fetch { database in
                let page = if let currentCursor {
                    try await database.records(continuingMatchFrom: currentCursor, desiredKeys: vocabularyKeys, resultsLimit: Self.recordsPerRequest)
                } else {
                    try await database.records(matching: CKQuery(recordType: "VocabularyEntry", predicate: NSPredicate(value: true)), inZoneWith: DictationLibrarySchema.zone, desiredKeys: vocabularyKeys, resultsLimit: Self.recordsPerRequest)
                }
                for (_, result) in page.matchResults { _ = try result.get() }
                return page
            }
            for (id, result) in page.matchResults {
                let value = try result.get()
                guard let text = value.encryptedValues["text"] as? String,
                      let normalized = value.encryptedValues["normalizedText"] as? String,
                      let created = value.encryptedValues["createdAt"] as? Date,
                      let deleted = value.encryptedValues["isDeleted"] as? Bool,
                      id.recordName == "vocabulary-" + LibraryFiles.hash(Data(normalized.utf8)) else { throw DictationLibraryError.invalidRecord(id.recordName) }
                if !deleted { terms.append((created, id.recordName, text)) }
            }
            cursor = page.queryCursor
        } while cursor != nil
        profile.dictionary = terms.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
        return profile
    }

    func saveProfile(_ profile: DictationProfile) async throws {
        let id = DictationLibrarySchema.recordID(DictationLibrarySchema.profileRecordName)
        let record: CKRecord
        do { record = try await configured { try await $0.record(for: id) } }
        catch let error as CKError where error.code == .unknownItem {
            record = CKRecord(recordType: DictationLibrarySchema.profileRecordType, recordID: id)
        }
        var preferences = profile
        preferences.dictionary = []
        let payload = try LibraryFiles.encode(preferences)
        record.encryptedValues[DictationLibrarySchema.payloadKey] = payload
        record.encryptedValues[DictationLibrarySchema.contentHashKey] = LibraryFiles.hash(payload)
        try await save(record)
    }

    func create(_ records: [CKRecord]) async throws {
        try await CloudKitRetry().run {
            do {
                let response = try await configured(bytes: BoundedCloud.assetBytes(records)) {
                    try await $0.modifyRecords(saving: records, deleting: [], savePolicy: .ifServerRecordUnchanged, atomically: true)
                }
                var rejected: [CKRecord.ID: any Error] = [:]
                for record in records {
                    switch response.saveResults[record.recordID] {
                    case .success?: continue
                    case .failure(let error)?: rejected[record.recordID] = error
                    case nil: throw DictationLibraryError.invalidRecord(record.recordID.recordName)
                    }
                }
                if !rejected.isEmpty { throw CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: rejected]) }
            } catch {
                try Self.acknowledge(error, for: records)
            }
        }
    }

    static func acknowledge(_ error: any Error, for records: [CKRecord]) throws {
        if let record = records.first, records.count == 1 { return try acknowledge(error, for: record) }
        guard let cloud = error as? CKError, cloud.code == .partialFailure, let items = cloud.partialErrorsByItemID else { throw error }
        let causes = records.compactMap { items[$0.recordID] }.filter { ($0 as? CKError)?.code != .batchRequestFailed }
        throw causes.first { DictationLibraryError($0).stopsPublication } ?? causes.first ?? error
    }

    static func acknowledge(_ error: any Error, for record: CKRecord) throws {
        if let cloud = error as? CKError {
            if cloud.code == .partialFailure, let item = cloud.partialErrorsByItemID?[record.recordID] {
                try acknowledge(item, for: record)
                return
            }
            if cloud.code == .serverRecordChanged {
                guard let existing = cloud.serverRecord,
                      existing.recordType == record.recordType,
                      let expected = record.encryptedValues[DictationLibrarySchema.contentHashKey] as? String,
                      existing.encryptedValues[DictationLibrarySchema.contentHashKey] as? String == expected else {
                    throw DictationLibraryError.contentConflict(record.recordID.recordName)
                }
                return
            }
        }
        throw error
    }

    func missing(_ ids: [CKRecord.ID]) async throws -> Set<CKRecord.ID> {
        var missing: Set<CKRecord.ID> = []
        for start in stride(from: 0, to: ids.count, by: Self.recordsPerRequest) {
            let batch = Array(ids[start..<min(start + Self.recordsPerRequest, ids.count)])
            let results: [CKRecord.ID: Result<CKRecord, any Error>]
            do { results = try await fetch {
                let results = try await $0.records(for: batch, desiredKeys: [])
                for result in results.values {
                    if case .failure(let error) = result, let cloud = error as? CKError, !Self.isMissing(cloud) { throw error }
                }
                return results
            } }
            catch let error as CKError where Self.isMissing(error) { missing.formUnion(batch); continue }
            for id in batch {
                switch results[id] {
                case .success?: continue
                case .failure(let error as CKError)? where Self.isMissing(error): missing.insert(id)
                case .failure(let error)?: throw error
                case nil: missing.insert(id)
                }
            }
        }
        return missing
    }

    func records(_ ids: [CKRecord.ID], desiredKeys: [String]) async throws -> [CKRecord.ID: CKRecord] {
        var found: [CKRecord.ID: CKRecord] = [:]
        for start in stride(from: 0, to: ids.count, by: Self.recordsPerRequest) {
            let batch = Array(ids[start..<min(start + Self.recordsPerRequest, ids.count)])
            let results: [CKRecord.ID: Result<CKRecord, any Error>]
            do { results = try await fetch {
                let results = try await $0.records(for: batch, desiredKeys: desiredKeys)
                for result in results.values {
                    if case .failure(let error) = result, !Self.isGone(error) { throw error }
                }
                return results
            } }
            catch where Self.isGone(error) { continue }
            for case (let id, .success(let record)) in results { found[id] = record }
        }
        return found
    }

    private static func isGone(_ error: any Error) -> Bool {
        guard let error = error as? CKError else { return false }
        return error.code == .unknownItem || error.code == .zoneNotFound
    }

    private static func isMissing(_ error: CKError) -> Bool {
        error.code == .unknownItem
    }

    func changes(since token: Data?, desiredKeys: [String]) async throws -> LibraryCloudPage {
        let previous = try token.map { try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }.flatMap { $0 }
        do {
            let page = try await fetch {
                let page = try await $0.recordZoneChanges(inZoneWith: DictationLibrarySchema.zone, since: previous, desiredKeys: desiredKeys, resultsLimit: Self.recordsPerRequest)
                for result in page.modificationResultsByID.values { _ = try result.get() }
                return page
            }
            return try LibraryCloudPage(
                records: page.modificationResultsByID.values.map { try $0.get().record },
                deletedCount: page.deletions.count,
                token: NSKeyedArchiver.archivedData(withRootObject: page.changeToken, requiringSecureCoding: true),
                moreComing: page.moreComing
            )
        } catch let error as CKError where error.code == .zoneNotFound {
            throw LibraryCloudError.zoneMissing
        } catch let error as CKError where error.code == .changeTokenExpired {
            throw LibraryCloudError.tokenExpired
        }
    }

    @concurrent func originalChunk(_ id: CKRecord.ID) async throws -> Data {
        let record = try await CloudKitRetry().run { try await configured(bytes: Int64(DictationLibrarySchema.chunkBytes)) { try await $0.record(for: id) } }
        guard record.recordType == DictationLibrarySchema.chunkRecordType,
              let asset = record[DictationLibrarySchema.originalAssetKey] as? CKAsset, let url = asset.fileURL else { throw DictationLibraryError.invalidRecord(id.recordName) }
        let bytes = try Data(contentsOf: url)
        guard record.encryptedValues[DictationLibrarySchema.contentHashKey] as? String == LibraryFiles.hash(bytes) else { throw DictationLibraryError.contentConflict(id.recordName) }
        return bytes
    }
}

struct CloudKitRetry: Sendable {
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var jitter: @Sendable () -> Double = { Double.random(in: 0.5...1.5) }

    func run<T>(_ operation: () async throws -> T) async throws -> T {
        var waited = 0.0
        for attempt in 0..<3 {
            try Task.checkCancellation()
            do { return try await operation() }
            catch let error as CKError where error.code == .operationCancelled && Task.isCancelled { throw CancellationError() }
            catch let error as CKError where [.networkFailure, .serviceUnavailable, .requestRateLimited, .zoneBusy].contains(error.code) {
                guard attempt < 2 else { throw error }
                let delay = error.retryAfterSeconds ?? pow(2, Double(attempt)) * jitter()
                guard delay.isFinite, delay >= 0, waited + delay <= 15 else { throw error }
                try await sleep(.seconds(delay))
                waited += delay
            }
        }
        preconditionFailure("Every retry attempt returns or throws")
    }
}
