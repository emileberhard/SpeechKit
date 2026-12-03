import CloudKit
import Foundation
import Testing
@testable import DictationLibrary

@Suite struct FormatCompatibilityTests {
    private struct ReleasedCapture: Decodable, Equatable {
        let formatVersion: Int
        let id: UUID
        let account: DictationAccountStamp?
        let source: String
        let startedAt: Date
        let sampleRate: Int?
        let plan: DictationPlan
        let finishedAt: Date?
        let interrupted: Bool
        let originalSHA256: String?
        let originalByteCount: Int64?
    }

    private struct ReleasedReplicaState: Codable {
        var token: Data?
        var lastCatchUpAt: Date?
        var reachedEnd = false
        var problems: [String] = []
    }

    @Test func capturesWrittenByReleasedVersionsDecodeAndReencodeUnchanged() throws {
        let stored = Data(#"{"account":{"accountIdentifier":"account-a","epoch":"8F1C2D3E-4B5A-4C6D-8E7F-9A0B1C2D3E4F"},"finishedAt":1800000010,"formatVersion":1,"id":"0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D","interrupted":false,"originalByteCount":10,"originalSHA256":"hash","plan":{"archiveEnabled":true,"cleanupEnabled":true,"context":"chat","dictionary":["Example"],"effectiveModel":"model-a","languages":["sv","en"],"preferredModel":"model-a","providerOptions":{},"thinkingLevel":"low"},"sampleRate":48000,"source":"test","startedAt":1800000000}"#.utf8)
        let capture = try LibraryFiles.decode(DictationCapture.self, from: stored)
        #expect(capture.account?.accountIdentifier == "account-a")
        #expect(capture.expectedAccount == nil)
        #expect(capture.plan.accountSession == nil)
        #expect(try LibraryFiles.encode(capture) == stored)
    }

    @Test func releasedDecodersReadCapturesThatCarryAnExpectedAccount() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        _ = try await TestSupport.verifiedStore(directory, cloud: cloud)
        await cloud.failAccount(CKError(.networkUnavailable))
        let store = try TestSupport.store(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .prose, capabilities: TestSupport.capabilities()), seconds: 0.2)
        let manifest = LibraryFiles(root: directory).folder(capture.id, account: nil).appending(path: "capture.json")
        let stored = try Data(contentsOf: manifest)
        let keys = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any]).keys
        #expect(keys.contains("expectedAccount"))
        let released = try LibraryFiles.decode(ReleasedCapture.self, from: stored)
        #expect(released.id == capture.id)
        #expect(released.account == nil)
        #expect(released.originalSHA256 == capture.originalSHA256)
    }

    @Test func publishedCaptureBytesDoNotDependOnLocalOwnership() throws {
        let plan = DictationPlan(profile: TestSupport.profile, context: .chat, capabilities: try TestSupport.capabilities(), owner: .expected("account-a"))
        let unverified = DictationPlan(unverifiedProfile: TestSupport.profile, context: .chat, capabilities: try TestSupport.capabilities())
        #expect(try LibraryFiles.encode(plan) == LibraryFiles.encode(unverified))
        let local = DictationCapture(formatVersion: 1, id: UUID(), account: DictationAccountStamp(accountIdentifier: "account-a", epoch: UUID()), source: "test",
            startedAt: Date(timeIntervalSince1970: 1_800_000_000), sampleRate: 48_000, plan: plan, finishedAt: Date(timeIntervalSince1970: 1_800_000_010),
            interrupted: false, originalSHA256: "hash", originalByteCount: 10, expectedAccount: "account-a")
        var released = local
        released.account = nil
        released.expectedAccount = nil
        #expect(try LibraryFiles.encode(local.publishedForm) == LibraryFiles.encode(released))
        #expect(try !String(decoding: LibraryFiles.encode(released), as: UTF8.self).contains("expectedAccount"))
    }

    @Test func releasedReplicasReadAndRewriteTheNewState() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory.appending(path: "producer"), cloud: cloud)
        _ = try await TestSupport.capture(store: store, plan: store.makePlan(context: .chat, capabilities: TestSupport.capabilities()), seconds: 0.2)
        try await store.publishPending()
        let root = directory.appending(path: "archive")
        let archive = try TestSupport.archive(root, cloud: cloud)
        try await archive.refresh()
        let stateURL = LibraryFiles(root: root).partition("account-a").appending(path: "state.json")
        let state = try LibraryFiles.read(ReleasedReplicaState.self, at: stateURL)
        #expect(state.reachedEnd)
        #expect(state.token != nil)
        try LibraryFiles.write(state, to: stateURL)
        let reopened = try TestSupport.archive(root, cloud: cloud)
        #expect(try await reopened.changes(since: archive.changes(since: nil).cursor).isComplete)
        #expect(try await reopened.refresh().newCaptureCount == 0)
    }
}
