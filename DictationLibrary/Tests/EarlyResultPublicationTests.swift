import CloudKit
import Foundation
import Testing
@testable import DictationLibrary

@Suite struct EarlyResultPublicationTests {
    private struct ReleasedResult: Decodable, Equatable {
        let id: UUID
        let captureID: UUID
        let createdAt: Date
        let kind: DictationResultKind
        let text: String
        let model: String
        let contextWasUsed: Bool
        let parentResultID: UUID?
        let plan: DictationPlan
    }

    private static func name(_ result: DictationResultVersion) -> String { DictationLibrarySchema.resultName(result.id) }

    @Test func releasedDecodersReadMarkedResultsAndUnmarkedResultsOmitDelivery() throws {
        let stored = Data(#"{"captureID":"0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D","contextWasUsed":false,"createdAt":1800000000,"id":"1A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D","kind":"providerOutput","model":"model-a","parentResultID":null,"plan":{"archiveEnabled":true,"cleanupEnabled":true,"context":"chat","dictionary":["Example"],"effectiveModel":"model-a","languages":["sv","en"],"preferredModel":"model-a","providerOptions":{},"thinkingLevel":"low"},"text":"hello"}"#.utf8)
        let unmarked = try LibraryFiles.decode(DictationResultVersion.self, from: stored)
        #expect(unmarked.delivery == nil)
        let reencoded = try LibraryFiles.encode(unmarked)
        #expect(try LibraryFiles.decode(ReleasedResult.self, from: reencoded) == LibraryFiles.decode(ReleasedResult.self, from: stored))
        #expect(!String(decoding: reencoded, as: UTF8.self).contains("delivery"))

        let marked = DictationResultVersion(id: unmarked.id, captureID: unmarked.captureID, createdAt: unmarked.createdAt, kind: .providerOutput, text: "mine", model: "model-a",
            contextWasUsed: false, parentResultID: UUID(), plan: unmarked.plan, delivery: .selected)
        let payload = try LibraryFiles.encode(marked)
        let released = try LibraryFiles.decode(ReleasedResult.self, from: payload)
        #expect(released.text == "mine" && released.parentResultID == marked.parentResultID)
        #expect(try LibraryFiles.decode(DictationResultVersion.self, from: payload) == marked)
        #expect(try LibraryFiles.encode(LibraryFiles.decode(DictationResultVersion.self, from: payload)) == payload)
    }

    @Test func selectedResultReachesCloudBeforeItsAudioIsSealed() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let writer = try await TestSupport.recording(store)
        let selected = TestSupport.result(for: writer, text: "ready", delivery: .selected)
        try await store.addResult(selected)
        try await TestSupport.eventually { await cloud.createdNames().contains(Self.name(selected)) }
        #expect(await cloud.createdNames() == [Self.name(selected)])

        _ = try await writer.finish()
        try await store.publishPending()
        let names = await cloud.createdNames()
        #expect(names.first == Self.name(selected))
        #expect(names.last == DictationLibrarySchema.captureName(writer.id))
        #expect(names.count > 2)
        #expect(names.dropFirst().dropLast().allSatisfy { $0.hasPrefix("original-") })
        #expect(await cloud.createAttempts.count { $0 == Self.name(selected) } == 1)
        #expect(try await store.status().pendingCaptureCount == 0)
    }

    @Test func unmarkedEmptyFailedAndUnfilteredResultsKeepCaptureFirstOrdering() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let writer = try await TestSupport.recording(store)
        let raw = TestSupport.result(for: writer, text: "everyone", delivery: .unfiltered)
        let results = [
            TestSupport.result(for: writer, text: " \n", delivery: .selected, parent: raw.id),
            raw,
            TestSupport.result(for: writer, text: "plain", delivery: nil),
            TestSupport.result(for: writer, text: "Error", delivery: .selected, kind: .failure),
            TestSupport.result(for: writer, text: "again", delivery: .retranscription)
        ]
        for result in results { try await store.addResult(result) }
        try await store.publishPending()
        #expect(await cloud.createdNames().isEmpty)

        _ = try await writer.finish()
        try await store.publishPending()
        let names = await cloud.createdNames()
        let capture = try #require(names.firstIndex(of: DictationLibrarySchema.captureName(writer.id)))
        #expect(Set(names[(capture + 1)...]) == Set(results.map(Self.name)))
        let selected = try #require(names.firstIndex(of: Self.name(results[0])))
        let parent = try #require(names.firstIndex(of: Self.name(raw)))
        #expect(selected < parent)
    }

    @Test func noRecoverableAudioMeansNoEarlyResult() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let writer = try await store.beginCapture(plan: store.makePlan(context: .chat, capabilities: TestSupport.capabilities()))
        try writer.configure(format: TestSupport.buffer(seconds: 0.1).format)
        try await store.addResult(TestSupport.result(for: writer, text: "phantom", delivery: .selected))
        try await store.publishPending()
        #expect(await cloud.createAttempts.isEmpty)
    }

    @Test func earlyReceiptSurvivesAConcurrentChunkUploadWithoutASecondSend() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let writer = try await TestSupport.recording(store)
        let plain = TestSupport.result(for: writer, text: "plain", delivery: nil)
        try await store.addResult(plain)
        _ = try await writer.finish()
        await cloud.holdCreate(named: DictationLibrarySchema.chunkName(writer.id, index: 0))
        let pass = Task { try await store.publishPending() }
        try await cloud.waitUntilCreateHeld()

        let selected = TestSupport.result(for: writer, text: "late selection", delivery: .selected)
        try await store.addResult(selected)
        try await TestSupport.eventually { await cloud.createdNames().contains(Self.name(selected)) }
        let receipts = LibraryFiles(root: directory).folder(writer.id, account: "account-a").appending(path: "published.json")
        try await TestSupport.eventually { (try? LibraryFiles.read([String].self, at: receipts).contains(Self.name(selected))) == true }

        await cloud.releaseCreate()
        let status = try await pass.value
        #expect(status.pendingCaptureCount == 0)
        let stored = Set(try LibraryFiles.read([String].self, at: receipts))
        #expect(stored.isSuperset(of: [Self.name(selected), Self.name(plain), DictationLibrarySchema.captureName(writer.id)]))
        #expect(await cloud.createAttempts.count { $0 == Self.name(selected) } == 1)
    }

    @Test func lostEarlyReceiptReplaysThroughTheContentHashCheck() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let writer = try await TestSupport.recording(store)
        let selected = TestSupport.result(for: writer, text: "ready", delivery: .selected)
        await cloud.failAfterSavingRecord(named: Self.name(selected))
        try await store.addResult(selected)
        try await TestSupport.eventually { await cloud.createAttempts.contains(Self.name(selected)) }
        _ = try await writer.finish()

        _ = consume store
        let reopened = try TestSupport.store(directory, cloud: cloud)
        _ = try await reopened.refresh()
        try await reopened.publishPending()
        #expect(await cloud.createAttempts.count { $0 == Self.name(selected) } > 1)
        #expect(await cloud.createdNames().count { $0 == Self.name(selected) } == 1)
        #expect(try await reopened.status().pendingCaptureCount == 0)
    }

    @Test func unconfirmedOrDepartedAccountsNeverSendEarly() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let writer = try await TestSupport.recording(store)
        await store.accountStatusDidChange()
        try await store.addResult(TestSupport.result(for: writer, text: "ready", delivery: .selected))
        await cloud.setAccount("account-b")
        await #expect(throws: DictationLibraryError.accountChanged) { try await store.publishPending() }
        #expect(await cloud.createAttempts.isEmpty)
        #expect(await store.confirmedSession() == nil)
    }

    @Test func passesEndWhenEarlyResultsAreAcknowledgedStalledOrFailing() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let writer = try await TestSupport.recording(store)
        let selected = TestSupport.result(for: writer, text: "ready", delivery: .selected)
        await cloud.holdCreate(named: Self.name(selected))
        try await store.addResult(selected)
        try await cloud.waitUntilCreateHeld()
        #expect(try await TestSupport.bounded { try await store.publishPending() }.pendingCaptureCount == 0)
        await cloud.releaseCreate()
        try await TestSupport.eventually { await cloud.createdNames().contains(Self.name(selected)) }
        #expect(try await TestSupport.bounded { try await store.publishPending() }.pendingCaptureCount == 0)
        #expect(try await TestSupport.bounded { try await store.publishPending() }.pendingCaptureCount == 0)

        let failing = try await TestSupport.recording(store)
        await cloud.failCreates(CKError(.serverRejectedRequest))
        try await store.addResult(TestSupport.result(for: failing, text: "rejected", delivery: .selected))
        let status = try await TestSupport.bounded { try await store.publishPending() }
        #expect(status.failures.map(\.captureID) == [failing.id])
        await cloud.failCreates(CKError(.networkUnavailable))
        await #expect(throws: DictationLibraryError.cloudFailure(domain: CKErrorDomain, code: CKError.networkUnavailable.rawValue)) {
            try await TestSupport.bounded { try await store.publishPending() }
        }
        #expect(await cloud.createAttempts.count { $0 == Self.name(selected) } == 1)
    }

    @Test func keyedAndUnpublishedReadsUseTheCaptureIndex() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let published = try await TestSupport.capture(store: store, plan: store.makePlan(context: .chat, capabilities: TestSupport.capabilities()), seconds: 0.2)
        try await store.publishPending()
        await cloud.failCreates(CKError(.networkUnavailable))
        let pending = try await TestSupport.capture(store: store, plan: store.makePlan(context: .chat, capabilities: TestSupport.capabilities()), seconds: 0.2)
        try await store.addResult(TestSupport.result(for: pending, text: "waiting"))
        #expect(try await store.unpublishedEntries().map(\.id) == [pending.id])
        #expect(try await store.entry(for: pending.id)?.results.map(\.text) == ["waiting"])
        #expect(try await store.entry(for: published.id)?.published == true)
        #expect(try await store.entry(for: UUID()) == nil)
    }
}
