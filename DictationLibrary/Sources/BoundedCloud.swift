import CloudKit
import Foundation

struct BoundedCloud: LibraryCloud {
    private static let callLimit = Duration.seconds(90)
    private static let slowestBytesPerSecond: Int64 = 16 * 1_024

    static let timeout = DictationLibraryError.cloudFailure(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)

    let cloud: any LibraryCloud
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    static func limit(bytes: Int64 = 0, requests: Int = 1) -> Duration {
        callLimit * max(requests, 1) + .seconds(bytes / slowestBytesPerSecond)
    }

    static func assetBytes(_ records: [CKRecord]) -> Int64 {
        records.reduce(0) { total, record in
            let url = (record[DictationLibrarySchema.originalAssetKey] as? CKAsset)?.fileURL
            return total + Int64((try? url?.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    private func bounded<T: Sendable>(_ limit: Duration = limit(), _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Self.bounded(limit, sleep: sleep, expired: Self.timeout, operation)
    }

    static func bounded<T: Sendable>(_ limit: Duration, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }, expired: any Error, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let (answers, answer) = AsyncThrowingStream<T, any Error>.makeStream()
        let call = Task {
            do {
                answer.yield(try await operation())
                answer.finish()
            } catch { answer.finish(throwing: error) }
        }
        let deadline = Task {
            try await sleep(limit)
            answer.finish(throwing: expired)
            call.cancel()
        }
        defer { deadline.cancel() }
        let first = Task {
            for try await value in answers { return value }
            throw CancellationError()
        }
        return try await withTaskCancellationHandler { try await first.value } onCancel: { call.cancel() }
    }

    func accountIdentifier() async throws -> String? { try await bounded { try await cloud.accountIdentifier() } }
    func profile() async throws -> DictationProfile? { try await bounded { try await cloud.profile() } }
    func saveProfile(_ profile: DictationProfile) async throws { try await bounded { try await cloud.saveProfile(profile) } }
    func create(_ records: [CKRecord]) async throws {
        try await bounded(Self.limit(bytes: Self.assetBytes(records))) { try await cloud.create(records) }
    }
    func missing(_ ids: [CKRecord.ID]) async throws -> Set<CKRecord.ID> {
        try await bounded(Self.limit(requests: ids.count / CloudKitLibraryCloud.recordsPerRequest + 1)) { try await cloud.missing(ids) }
    }
    func records(_ ids: [CKRecord.ID], desiredKeys: [String]) async throws -> [CKRecord.ID: CKRecord] {
        try await bounded(Self.limit(requests: ids.count / CloudKitLibraryCloud.recordsPerRequest + 1)) { try await cloud.records(ids, desiredKeys: desiredKeys) }
    }
    func changes(since token: Data?, desiredKeys: [String]) async throws -> LibraryCloudPage {
        try await bounded { try await cloud.changes(since: token, desiredKeys: desiredKeys) }
    }
    func originalChunk(_ id: CKRecord.ID) async throws -> Data {
        try await bounded(Self.limit(bytes: Int64(DictationLibrarySchema.chunkBytes))) { try await cloud.originalChunk(id) }
    }
}

struct BoundedRecordCloud: LibraryRecordCloud {
    let cloud: any LibraryRecordCloud

    private func bounded<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        try await BoundedCloud.bounded(BoundedCloud.limit(), expired: BoundedCloud.timeout, operation)
    }

    func accountIdentifier() async throws -> String? { try await bounded { try await cloud.accountIdentifier() } }
    func record(named name: String) async throws -> CKRecord? { try await bounded { try await cloud.record(named: name) } }
    func save(_ record: CKRecord) async throws { try await bounded { try await cloud.save(record) } }
}
