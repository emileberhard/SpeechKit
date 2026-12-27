import CloudKit
import Foundation
import Testing
@testable import DictationLibrary

@Suite struct OwnerlessAdoptionTests {
    private struct ReleasedVerifiedAccount: Decodable {
        let accountIdentifier: String
    }

    private static func unverifiedPlan() throws -> DictationPlan {
        DictationPlan(unverifiedProfile: TestSupport.profile, context: .prose, capabilities: try TestSupport.capabilities())
    }

    @Test func aCaptureWrittenBy0101IsAdoptedAndPublishedExactlyOnce() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let scratchRoot = directory.appending(path: "scratch")
        let scratch = try TestSupport.store(scratchRoot, cloud: FakeCloud(account: nil))
        let source = try await TestSupport.capture(store: scratch, plan: Self.unverifiedPlan())
        let sha = try #require(source.originalSHA256)
        let bytes = try #require(source.originalByteCount)
        let rate = try #require(source.sampleRate)

        let library = directory.appending(path: "library")
        let files = LibraryFiles(root: library)
        let folder = files.folder(source.id, account: nil)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: LibraryFiles(root: scratchRoot).folder(source.id, account: nil).appending(path: "original.caf"), to: folder.appending(path: "original.caf"))
        let manifest = """
        {"finishedAt":1700000030,"formatVersion":1,"id":"\(source.id.uuidString)","interrupted":false,"originalByteCount":\(bytes),"originalSHA256":"\(sha)",\
        "plan":{"archiveEnabled":true,"cleanupEnabled":true,"context":"prose","dictionary":["Example"],"effectiveModel":"model-a","languages":["sv","en"],\
        "preferredModel":"model-a","providerOptions":{},"thinkingLevel":"low"},"sampleRate":\(rate),"source":"older-app","startedAt":1700000000}
        """
        try Data(manifest.utf8).write(to: folder.appending(path: "capture.json"))
        try Data(#"{"accountIdentifier":"account-a"}"#.utf8).write(to: files.root.appending(path: "account.json"))

        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(library, cloud: cloud)
        #expect(try await store.ownership(ofCapture: source.id) == .awaitingVerification)
        #expect(try await store.status().pendingCaptureCount == 1)
        let published = try await store.publishPending()
        #expect(published.pendingCaptureCount == 0)
        #expect(published.heldCaptureCount == 0)
        #expect(try await store.ownership(ofCapture: source.id) == .current)
        let created = await cloud.createCount

        _ = try await store.publishPending()
        _ = consume store
        let reopened = try await TestSupport.verifiedStore(library, cloud: cloud)
        _ = try await reopened.publishPending()
        #expect(await cloud.createCount == created)
        let captureName = DictationLibrarySchema.captureName(source.id)
        #expect(await cloud.createdNames().filter { $0 == captureName }.count == 1)
        let payload = try #require(await cloud.payload(named: captureName))
        #expect(try LibraryFiles.decode(DictationCapture.self, from: payload).source == "older-app")
        #expect(try await reopened.entries().map(\.id) == [source.id])
    }

    @Test func anOwnerlessCaptureStartedBeforeAnAccountSwitchStaysLocal() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let first = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let before = try await TestSupport.capture(store: first, plan: Self.unverifiedPlan())

        await cloud.setAccount("account-b")
        _ = consume first
        let relaunched = try await TestSupport.verifiedStore(directory, cloud: cloud)
        #expect(relaunched.accountSession()?.accountIdentifier == "account-b")
        let account = try LibraryFiles.read(VerifiedAccount.self, at: LibraryFiles(root: directory).root.appending(path: "account.json"))
        #expect(account.accountIdentifier == "account-b")
        #expect(account.since != nil)
        #expect(try LibraryFiles.read(ReleasedVerifiedAccount.self, at: LibraryFiles(root: directory).root.appending(path: "account.json")).accountIdentifier == "account-b")

        let after = try await TestSupport.capture(store: relaunched, plan: Self.unverifiedPlan())
        #expect(try await relaunched.ownership(ofCapture: before.id) == .held)
        #expect(try await relaunched.ownership(ofCapture: after.id) == .awaitingVerification)
        let status = try await relaunched.publishPending()
        #expect(status.heldCaptureCount == 1)
        #expect(status.unverifiedCaptureCount == 1)
        #expect(status.failures.isEmpty)
        let names = await cloud.records.keys
        #expect(!names.contains(DictationLibrarySchema.captureName(before.id)))
        #expect(names.contains(DictationLibrarySchema.captureName(after.id)))
        #expect(try await relaunched.entries().map(\.id) == [after.id])
        #expect(FileManager.default.fileExists(atPath: LibraryFiles(root: directory).folder(before.id, account: nil).appending(path: "original.caf").path))
    }

    @Test func aSignOutKeepsTheSwitchEvidenceAndForgetsThePlanningAccount() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let underA = try await TestSupport.capture(store: store, plan: Self.unverifiedPlan())

        await cloud.setAccount(nil)
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await store.refresh() }
        _ = consume store
        let relaunched = try TestSupport.store(directory, cloud: cloud)
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await relaunched.makePlan(context: .prose, capabilities: TestSupport.capabilities()) }
        #expect(try await relaunched.ownership(ofCapture: underA.id) == .held)

        await cloud.setAccount("account-b")
        _ = try await relaunched.refresh()
        _ = try await relaunched.publishPending()
        #expect(await cloud.createCount == 0)
        #expect(try await relaunched.ownership(ofCapture: underA.id) == .held)
    }

    @Test func theSameAccountReturningAfterASignOutAdoptsItsCaptures() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: store, plan: Self.unverifiedPlan())

        await cloud.setAccount(nil)
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await store.refresh() }
        await cloud.setAccount("account-a")
        _ = try await store.refresh()
        _ = try await store.publishPending()
        #expect(try await store.ownership(ofCapture: capture.id) == .current)
        #expect(await cloud.records.keys.contains(DictationLibrarySchema.captureName(capture.id)))
        #expect(try LibraryFiles.read(VerifiedAccount.self, at: LibraryFiles(root: directory).root.appending(path: "account.json")).since == nil)
    }
}
