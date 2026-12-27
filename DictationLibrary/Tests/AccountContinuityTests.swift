import CloudKit
import Foundation
import Testing
@testable import DictationLibrary

@Suite struct AccountContinuityTests {
    @Test func aRelaunchWithoutICloudPlansAgainstTheLastVerifiedAccount() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        _ = try await TestSupport.verifiedStore(directory, cloud: cloud)
        await cloud.failAccount(CKError(.networkUnavailable))
        let relaunched = try TestSupport.store(directory, cloud: cloud)
        await #expect(throws: DictationLibraryError.cloudFailure(domain: CKErrorDomain, code: CKError.networkUnavailable.rawValue)) { try await relaunched.refresh() }
        #expect(relaunched.accountSession() == nil)

        let plan = try await relaunched.makePlan(context: .prose, capabilities: TestSupport.capabilities())
        #expect(plan.accountSession == nil)
        #expect(plan.dictionary == TestSupport.profile.dictionary)
        let capture = try await TestSupport.capture(store: relaunched, plan: plan)
        #expect(try await relaunched.ownership(ofCapture: capture.id) == .awaitingVerification)
        #expect(try await relaunched.capture(id: capture.id)?.plan == plan)
        let waiting = try await relaunched.status()
        #expect(waiting.pendingCaptureCount == 1)
        #expect(waiting.heldCaptureCount == 0)
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await relaunched.publishPending() }

        await cloud.failAccount(nil)
        _ = try await relaunched.refresh()
        let published = try await relaunched.publishPending()
        #expect(published.pendingCaptureCount == 0)
        #expect(published.heldCaptureCount == 0)
        #expect(try await relaunched.ownership(ofCapture: capture.id) == .current)
        let payload = try #require(await cloud.payload(named: DictationLibrarySchema.captureName(capture.id)))
        let keys = try #require(try JSONSerialization.jsonObject(with: payload) as? [String: Any]).keys
        #expect(!keys.contains("expectedAccount"))
        #expect(!keys.contains("account"))
    }

    @Test(arguments: [false, true])
    func anExpectedCaptureWaitsUnderAnotherAccountAndPublishesWhenItsAccountReturns(verifyBeforeRecording: Bool) async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let library = directory.appending(path: "library")
        _ = try await TestSupport.verifiedStore(library, cloud: cloud)
        var store = try TestSupport.store(library, cloud: cloud)
        let plan = try await store.makePlan(context: .prose, capabilities: TestSupport.capabilities())

        await cloud.setAccount("account-b")
        if verifyBeforeRecording { try await store.refresh() }
        let capture = try await TestSupport.capture(store: store, plan: plan)
        let hash = try #require(capture.originalSHA256)
        let result = TestSupport.result(for: capture)
        try await store.addResult(result)

        try await store.refresh()
        #expect(store.accountSession()?.accountIdentifier == "account-b")
        let mismatched = try await store.status()
        #expect(mismatched.heldCaptureCount == 1)
        #expect(mismatched.unverifiedCaptureCount == 1)
        #expect(try await store.ownership(ofCapture: capture.id) == .held)
        let underB = try await store.publishPending()
        #expect(underB.failures.isEmpty)
        _ = consume store
        store = try await TestSupport.verifiedStore(library, cloud: cloud, capacity: underB.usedBytes)
        try await store.publishPending()
        #expect(await cloud.createAttempts.isEmpty)
        #expect(try await store.ownership(ofCapture: capture.id) == .held)
        #expect(try await store.entries().isEmpty)
        let folder = LibraryFiles(root: library).folder(capture.id, account: nil)
        let quarantined = try LibraryFiles.read(DictationCapture.self, at: folder.appending(path: "capture.json"))
        #expect(quarantined.expectedAccount == "account-a")
        #expect(try LibraryFiles.hashFile(folder.appending(path: "original.caf")) == hash)

        await cloud.setAccount("account-a")
        await #expect(throws: DictationLibraryError.accountChanged) { try await store.refresh() }
        _ = try await store.refresh()
        #expect(try await store.ownership(ofCapture: capture.id) == .awaitingVerification)
        _ = try await store.publishPending()
        #expect(try await store.ownership(ofCapture: capture.id) == .current)

        let archive = try TestSupport.archive(directory.appending(path: "archive"), cloud: cloud)
        try await archive.refresh()
        #expect(try await archive.entry(for: capture.id)?.results == [result])
        let original = try await archive.original(for: capture.id)
        #expect(try LibraryFiles.hashFile(original) == hash)
    }

    @Test func awaitingCapturesAreHeldWhileSignedOutAndPublishWhenTheSameAccountReturns() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        _ = try await TestSupport.verifiedStore(directory, cloud: cloud)
        await cloud.failAccount(CKError(.networkUnavailable))
        let store = try TestSupport.store(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .prose, capabilities: TestSupport.capabilities()))

        await cloud.failAccount(nil)
        await cloud.setAccount(nil)
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await store.refresh() }
        #expect(try await store.ownership(ofCapture: capture.id) == .held)
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await store.capture(id: capture.id) }
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await store.makePlan(context: .prose, capabilities: TestSupport.capabilities()) }

        await cloud.setAccount("account-a")
        _ = try await store.refresh()
        #expect(try await store.ownership(ofCapture: capture.id) == .awaitingVerification)
        _ = try await store.publishPending()
        #expect(try await store.ownership(ofCapture: capture.id) == .current)
        #expect(await cloud.records.keys.contains(DictationLibrarySchema.captureName(capture.id)))
    }

    @Test func anAccountNotificationKeepsTheSessionAndStopsStamping() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let lease = try #require(store.accountSession())
        let earlyPlan = try await store.makePlan(context: .chat, capabilities: TestSupport.capabilities())
        let sending = try await TestSupport.capture(store: store, plan: earlyPlan)
        await cloud.holdCreate(named: DictationLibrarySchema.chunkName(sending.id, index: 0))
        let pass = Task { try await store.publishPending() }
        try await cloud.waitUntilCreateHeld()
        await store.accountStatusDidChange()
        await cloud.releaseCreate()
        await #expect(throws: DictationLibraryError.accountChanged) { try await pass.value }
        #expect(await cloud.createCount == 1)
        #expect(store.accountSession() == lease)

        let unconfirmedPlan = try await store.makePlan(context: .chat, capabilities: TestSupport.capabilities())
        #expect(unconfirmedPlan.accountSession == nil)
        let late = try await TestSupport.capture(store: store, plan: earlyPlan)
        let unconfirmed = try await TestSupport.capture(store: store, plan: unconfirmedPlan)
        for id in [late.id, unconfirmed.id] {
            #expect(try await store.ownership(ofCapture: id) == .awaitingVerification)
        }
        let waiting = try await store.status()
        #expect(waiting.pendingCaptureCount == 3)
        #expect(waiting.heldCaptureCount == 0)

        _ = try await store.refresh()
        #expect(store.accountSession() == lease)
        let published = try await store.publishPending()
        #expect(published.pendingCaptureCount == 0)
        #expect(published.heldCaptureCount == 0)
        for capture in [sending, late, unconfirmed] {
            #expect(try await store.ownership(ofCapture: capture.id) == .current)
            #expect(await cloud.records.keys.contains(DictationLibrarySchema.captureName(capture.id)))
        }
    }
}
