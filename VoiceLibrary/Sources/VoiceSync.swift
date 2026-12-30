import CloudKit
import DictationLibrary
import Foundation
import SpeakerRecognition

public enum VoiceSyncError: Error, Equatable, Sendable {
    case accountChanged
    case contention
}

public actor VoiceSync {
    private static let attempts = 4

    private let cloud: any LibraryRecordCloud
    private let accountIdentifier: String
    private let profiles: VoiceProfileStore

    public init(containerIdentifier: String, accountIdentifier: String, profiles: VoiceProfileStore) throws {
        self.init(cloud: try DictationLibrarySchema.cloud(containerIdentifier: containerIdentifier), accountIdentifier: accountIdentifier, profiles: profiles)
    }

    init(cloud: any LibraryRecordCloud, accountIdentifier: String, profiles: VoiceProfileStore) {
        self.cloud = cloud
        self.accountIdentifier = accountIdentifier
        self.profiles = profiles
    }

    public func sync(sharingSamples: Bool) async throws {
        for _ in 0..<Self.attempts {
            try await verifyAccount()
            let record = try await cloud.record(named: DictationLibrarySchema.voiceRecordName)
            try await verifyAccount()
            let saved = try record.map(Self.voice) ?? SharedVoice()
            let merged = try await profiles.merge(saved, sharingSamples: sharingSamples)
            guard merged.isWorthSaving(over: saved, now: .now) else { return }
            let update = record ?? DictationLibrarySchema.voiceRecord(voice: Data())
            update.encryptedValues[DictationLibrarySchema.voiceKey] = try JSONEncoder().encode(merged)
            do { return try await cloud.save(update) }
            catch let error as CKError where Self.isConflict(error, for: update.recordID) { continue }
        }
        throw VoiceSyncError.contention
    }

    private func verifyAccount() async throws {
        guard try await cloud.accountIdentifier() == accountIdentifier else { throw VoiceSyncError.accountChanged }
    }

    private static func voice(in record: CKRecord) throws -> SharedVoice {
        guard let data = record.encryptedValues[DictationLibrarySchema.voiceKey] as? Data else {
            throw DictationLibraryError.invalidRecord(record.recordID.recordName)
        }
        return try JSONDecoder().decode(SharedVoice.self, from: data)
    }

    private static func isConflict(_ error: CKError, for id: CKRecord.ID) -> Bool {
        error.code == .serverRecordChanged || (error.partialErrorsByItemID?[id] as? CKError)?.code == .serverRecordChanged
    }
}
