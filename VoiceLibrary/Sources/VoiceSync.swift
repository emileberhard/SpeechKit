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
    public private(set) var hasReadICloud = false

    public init(containerIdentifier: String, accountIdentifier: String, profiles: VoiceProfileStore) throws {
        self.init(cloud: try DictationLibrarySchema.cloud(containerIdentifier: containerIdentifier), accountIdentifier: accountIdentifier, profiles: profiles)
    }

    init(cloud: any LibraryRecordCloud, accountIdentifier: String, profiles: VoiceProfileStore) {
        self.cloud = cloud
        self.accountIdentifier = accountIdentifier
        self.profiles = profiles
    }

    public func sync(sharesSamples: @Sendable () async -> Bool) async throws {
        for _ in 0..<Self.attempts {
            try await verifyAccount()
            let record = try await cloud.record(named: DictationLibrarySchema.voiceRecordName)
            try await verifyAccount()
            let saved = try record.map(Self.voice) ?? SharedVoice()
            let sharing = await sharesSamples()
            let merged = try await profiles.merge(saved, sharingSamples: sharing)
            hasReadICloud = true
            guard merged.isWorthSaving(over: saved) else { return }
            let update = record ?? DictationLibrarySchema.voiceRecord(voice: Data())
            update.encryptedValues[DictationLibrarySchema.voiceKey] = try JSONEncoder().encode(merged)
            try await verifyAccount()
            guard await sharesSamples() == sharing else { continue }
            try profiles.requireActive()
            do { return try await cloud.save(update) } catch let error as CKError {
                switch Self.reason(error, for: update.recordID) {
                case .serverRecordChanged: continue
                case .zoneNotFound: return
                default: throw error
                }
            }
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

    private static func reason(_ error: CKError, for id: CKRecord.ID) -> CKError.Code {
        (error.partialErrorsByItemID?[id] as? CKError)?.code ?? error.code
    }
}
