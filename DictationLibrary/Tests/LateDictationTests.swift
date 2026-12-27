import CloudKit
import Foundation
import Testing
@testable import DictationLibrary

@Suite struct LateDictationTests {
    private static func schedule(_ sleeper: ManualSleeper) -> PublicationSchedule {
        PublicationSchedule(sleep: { try await sleeper.sleep($0) }, jitter: { 1 }, networkPaths: { AsyncStream { _ in } })
    }

    private static func captured(_ store: DictationLibraryStore, seconds: Double = 0.2) async throws -> DictationCapture {
        try await TestSupport.capture(store: store, plan: store.makePlan(context: .prose, capabilities: TestSupport.capabilities()), seconds: seconds)
    }

    private static func chunk(_ capture: DictationCapture) -> String { DictationLibrarySchema.chunkName(capture.id, index: 0) }
    private static func metadata(_ capture: DictationCapture) -> String { DictationLibrarySchema.captureName(capture.id) }

    @Test func aCancelledPassRetriesWithoutAnotherRequest() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleeper = ManualSleeper()
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try TestSupport.store(directory, cloud: cloud, schedule: Self.schedule(sleeper))
        _ = try await store.refresh()
        let capture = try await Self.captured(store)
        await cloud.holdCreate(named: Self.chunk(capture))
        await cloud.failCreates(CKError(.operationCancelled))
        let pass = Task { try await store.publishPending() }
        try await cloud.waitUntilCreateHeld()
        pass.cancel()
        await cloud.releaseCreate()
        await #expect(throws: CancellationError.self) { try await pass.value }
        let pending = try await store.status()
        #expect(pending.failures.isEmpty)
        #expect(pending.pendingCaptureCount == 1)
        await cloud.failCreates(nil)
        _ = try await sleeper.waitForRequests(1)
        sleeper.releaseAll()
        try await TestSupport.eventually { await cloud.createdNames().contains(Self.metadata(capture)) }
    }

    @Test func oneUploadThatKeepsFailingDoesNotHoldUpOlderDictations() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let older = try await Self.captured(store)
        let stuck = try await Self.captured(store)
        await cloud.failCreate(named: Self.chunk(stuck), with: CKError(.networkFailure))
        for _ in 0..<2 {
            await #expect(throws: DictationLibraryError.cloudFailure(domain: CKErrorDomain, code: CKError.networkFailure.rawValue)) {
                try await store.publishPending()
            }
        }
        #expect(await cloud.createdNames().contains(Self.metadata(older)))
        await cloud.failCreate(named: Self.chunk(stuck), with: nil)
        #expect(try await store.publishPending().pendingCaptureCount == 0)
    }

    @Test func aTextThatFailsWhileAPassRunsIsRetried() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleeper = ManualSleeper()
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try TestSupport.store(directory, cloud: cloud, schedule: Self.schedule(sleeper))
        _ = try await store.refresh()
        let other = try await Self.captured(store)
        let writer = try await TestSupport.recording(store, seconds: 0.2)
        let selected = TestSupport.result(for: writer, text: "ready", delivery: .selected)
        let text = DictationLibrarySchema.resultName(selected.id)
        await cloud.holdCreate(named: text)
        await cloud.failCreate(named: text, with: CKError(.networkFailure))
        try await store.addResult(selected)
        try await cloud.waitUntilCreateHeld(named: text)
        _ = try await writer.finish()
        await cloud.holdCreate(named: Self.chunk(other))
        let pass = Task { try await store.publishPending() }
        try await cloud.waitUntilCreateHeld(named: Self.chunk(other))
        await cloud.releaseCreate(named: text)
        try await TestSupport.eventually { await cloud.createAttempts.contains(text) }
        await cloud.releaseCreate(named: Self.chunk(other))
        _ = await pass.result
        _ = try await sleeper.waitForRequests(1)
        await cloud.failCreate(named: text, with: nil)
        sleeper.releaseAll()
        try await TestSupport.eventually { try await store.status().pendingCaptureCount == 0 }
        #expect(await cloud.createdNames().contains(text))
    }

    @Test func anUploadThatNeverAnswersDoesNotHoldUpLaterDictations() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleeper = ManualSleeper()
        let deadlines = ManualSleeper()
        let cloud = FakeCloud(profile: TestSupport.profile)
        let bounded = BoundedCloud(cloud: cloud, sleep: { try await deadlines.sleep($0) })
        let store = try TestSupport.store(directory, cloud: bounded, schedule: Self.schedule(sleeper))
        _ = try await store.refresh()
        let hung = try await Self.captured(store)
        await cloud.holdCreate(named: Self.chunk(hung))
        let pass = Task { try await store.publishPending() }
        try await cloud.waitUntilCreateHeld()
        let later = try await Self.captured(store)
        deadlines.releaseAll()
        await #expect(throws: DictationLibraryError.cloudFailure(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)) { try await pass.value }
        let waiting = try #require(await store.deliveries().first { $0.id == hung.id })
        #expect(waiting.savedAt != nil && waiting.attemptedAt != nil && waiting.failedAt != nil && waiting.sentAt == nil)
        #expect(waiting.lastError == "NSURLErrorDomain -1001")
        try await TestSupport.eventually {
            sleeper.releaseAll()
            let names = await cloud.createdNames()
            return names.contains(Self.metadata(later)) && names.contains(Self.metadata(hung))
        }
        try await TestSupport.eventually {
            let sent = await store.deliveries().filter { $0.sentAt != nil }
            return Set(sent.map(\.id)) == [later.id, hung.id]
        }
        await cloud.releaseCreate()
    }
}

@Suite struct FullStorageTests {
    @Test func aFullStoreStillKeepsTextAndDrainsOnceCloudHasTheDictations() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let filling = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let plan = try await filling.makePlan(context: .prose, capabilities: TestSupport.capabilities())
        var captures: [DictationCapture] = []
        for _ in 0..<4 { captures.append(try await TestSupport.capture(store: filling, plan: plan, seconds: 0.5)) }

        _ = consume filling
        let full = try await TestSupport.verifiedStore(directory, cloud: cloud, capacity: LibraryFiles(root: directory).usedBytes())
        let next = try await full.makePlan(context: .prose, capabilities: TestSupport.capabilities())
        let error = try await #require(throws: DictationLibraryError.self) { try await full.beginCapture(plan: next) }
        guard case .capacityExceeded = error else {
            Issue.record("Expected a full store, got \(error)")
            return
        }
        let text = TestSupport.result(for: captures[0], text: "kept")
        try await full.addResult(text)
        let status = try await full.publishPending()
        #expect(status.failures.isEmpty && status.pendingCaptureCount == 0)
        #expect(await cloud.createdNames().contains(DictationLibrarySchema.resultName(text.id)))
        #expect(status.usedBytes < status.capacityBytes)
        _ = try await full.beginCapture(plan: next)
    }

    @Test func aStoreFilledWhileOfflineDrainsOnceTheAccountIsKnown() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        _ = try await TestSupport.verifiedStore(directory, cloud: cloud)
        await cloud.failAccount(CKError(.networkUnavailable))
        let offline = try TestSupport.store(directory, cloud: cloud)
        let plan = try await offline.makePlan(context: .prose, capabilities: TestSupport.capabilities())
        for _ in 0..<4 { _ = try await TestSupport.capture(store: offline, plan: plan, seconds: 0.5) }

        await cloud.failAccount(nil)
        _ = consume offline
        let full = try await TestSupport.verifiedStore(directory, cloud: cloud, capacity: LibraryFiles(root: directory).usedBytes())
        let status = try await full.publishPending()
        #expect(status.failures.isEmpty && status.pendingCaptureCount == 0 && status.unverifiedCaptureCount == 0)
        #expect(await cloud.createdNames().count { $0.hasPrefix("capture-") } == 4)
    }
}
