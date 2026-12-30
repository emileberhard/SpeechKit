import CloudKit
import DictationLibrary
import Foundation
import Synchronization
import Testing
import VoicePrints
@testable import SpeakerRecognition
@testable import VoiceLibrary

private actor VoiceCloud: LibraryRecordCloud {
    private var account = "account-a"
    private var stored: CKRecord?
    private(set) var saves = 0
    private var beforeSave: (@Sendable (VoiceCloud) async throws -> Void)?
    private var afterRead: (@Sendable (VoiceCloud) async -> Void)?
    private var isBusy = false
    private var hasZone = true

    func switchAccount() { account = "account-b" }
    func stayBusy() { isBusy = true }
    func removeZone() { hasZone = false }
    func runBeforeNextSave(_ action: @escaping @Sendable (VoiceCloud) async throws -> Void) { beforeSave = action }
    func runAfterNextRead(_ action: @escaping @Sendable (VoiceCloud) async -> Void) { afterRead = action }

    func accountIdentifier() -> String? { account }

    func record(named name: String) async -> CKRecord? {
        let record = stored?.copy() as? CKRecord
        if let action = afterRead { afterRead = nil; await action(self) }
        return record
    }

    func save(_ record: CKRecord) async throws {
        if let action = beforeSave {
            beforeSave = nil
            try await action(self)
            throw CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [record.recordID: CKError(.serverRecordChanged)]])
        }
        if !hasZone { throw CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [record.recordID: CKError(.zoneNotFound)]]) }
        if isBusy { throw CKError(.serverRecordChanged) }
        stored = record.copy() as? CKRecord
        saves += 1
    }

    func voice() throws -> SharedVoice? {
        guard let data = stored?.encryptedValues[DictationLibrarySchema.voiceKey] as? Data else { return nil }
        return try JSONDecoder().decode(SharedVoice.self, from: data)
    }
}

@Suite("Voice sync")
struct VoiceSyncTests {
    private final class Device: Sendable {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let profiles: VoiceProfileStore
        let sync: VoiceSync

        init(_ cloud: VoiceCloud) {
            profiles = VoiceProfileStore(accountDirectory: directory)
            sync = VoiceSync(cloud: cloud, accountIdentifier: "account-a", profiles: profiles)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func hear(_ axis: Int, times: Int = 5) async throws {
            for _ in 0..<times {
                let voice = VoicePrint<SpeakerModel>(normalizing: (0..<SpeakerModel.dimension).map { $0 == axis ? 1 : 0 })!
                try await profiles.learn(VoiceSample(recording: UUID(), startedAt: .now, embedding: voice))
            }
        }
    }

    @Test func aVoiceLearnedOnOneDeviceIsKnownOnTheNext() async throws {
        let cloud = VoiceCloud()
        let (mac, phone) = (Device(cloud), Device(cloud))
        try await mac.hear(0)
        try await mac.sync.sync { true }
        try await mac.sync.sync { true }
        #expect(await cloud.saves == 1)
        try await phone.sync.sync { true }
        #expect(await cloud.saves == 1)
        #expect(try await phone.profiles.profile().trustedMean == mac.profiles.profile().trustedMean)
        #expect(try await phone.profiles.profile().isTrusted)
    }

    @Test func aForgetThatRacesASaveWins() async throws {
        let cloud = VoiceCloud()
        let (mac, phone) = (Device(cloud), Device(cloud))
        try await phone.hear(0)
        try await mac.hear(0)
        let forgottenAt = Date.now + 1
        await cloud.runBeforeNextSave { _ in
            try await phone.profiles.forget(learnedBefore: forgottenAt)
            try await phone.sync.sync { true }
        }
        try await mac.sync.sync { true }
        #expect(try await cloud.voice()?.samples.isEmpty == true)
        #expect(try await cloud.voice()?.forgottenAt == forgottenAt)
        #expect(try await mac.profiles.profile().samples.isEmpty)
    }

    @Test func forgettingReachesICloudWhileSamplesAreNotShared() async throws {
        let cloud = VoiceCloud()
        let mac = Device(cloud)
        try await mac.hear(0)
        try await mac.sync.sync { false }
        #expect(await cloud.saves == 0)
        try await mac.sync.sync { true }
        try await mac.profiles.forget(learnedBefore: .now + 1)
        try await mac.sync.sync { false }
        #expect(try await cloud.voice()?.samples.isEmpty == true)
    }

    @Test func anotherAccountsVoiceIsNeverMixedIn() async throws {
        let cloud = VoiceCloud()
        let (mac, phone) = (Device(cloud), Device(cloud))
        try await mac.hear(0)
        try await mac.sync.sync { true }
        await cloud.runAfterNextRead { await $0.switchAccount() }
        await #expect(throws: VoiceSyncError.accountChanged) { try await phone.sync.sync { true } }
        #expect(try await phone.profiles.profile().samples.isEmpty)
    }

    @Test(arguments: [1, 2])
    func aRetiredProfileSendsNothing(whenAskedForConsent question: Int) async throws {
        let cloud = VoiceCloud()
        let mac = Device(cloud)
        try await mac.hear(0)
        let asked = Mutex(0)
        await #expect(throws: CancellationError.self) {
            try await mac.sync.sync {
                if asked.withLock({ $0 += 1; return $0 }) == question { mac.profiles.retire() }
                return true
            }
        }
        #expect(await cloud.saves == 0)
    }

    @Test func consentWithdrawnBeforeTheSaveSharesNothing() async throws {
        let cloud = VoiceCloud()
        let mac = Device(cloud)
        try await mac.hear(0)
        let asked = Mutex(0)
        try await mac.sync.sync { asked.withLock { $0 += 1; return $0 == 1 } }
        #expect(await cloud.saves == 0)
    }

    @Test func onlyASuccessfulReadTellsWhetherAVoiceIsShared() async throws {
        let cloud = VoiceCloud()
        let mac = Device(cloud)
        await cloud.switchAccount()
        await #expect(throws: VoiceSyncError.accountChanged) { try await mac.sync.sync { true } }
        #expect(await !mac.sync.hasReadICloud)
        let phone = Device(VoiceCloud())
        try await phone.sync.sync { false }
        #expect(await phone.sync.hasReadICloud)
    }

    @Test func theVoiceWaitsUntilTheLibraryHasAZone() async throws {
        let cloud = VoiceCloud()
        let mac = Device(cloud)
        try await mac.hear(0)
        await cloud.removeZone()
        try await mac.sync.sync { true }
        #expect(await cloud.saves == 0)
        #expect(try await mac.profiles.profile().isTrusted)
    }

    @Test func endlessConflictsEnd() async throws {
        let cloud = VoiceCloud()
        let mac = Device(cloud)
        try await mac.hear(0)
        await cloud.stayBusy()
        await #expect(throws: VoiceSyncError.contention) { try await mac.sync.sync { true } }
        #expect(try await mac.profiles.profile().isTrusted)
    }
}
