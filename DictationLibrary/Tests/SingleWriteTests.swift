import CloudKit
import Foundation
import Testing
@testable import DictationLibrary

@Suite struct SingleWriteTests {
    private static let window = Duration.seconds(5)

    private static func names(_ capture: DictationCapture, _ results: [DictationResultVersion]) -> Set<String> {
        Set([DictationLibrarySchema.captureName(capture.id), DictationLibrarySchema.chunkName(capture.id, index: 0)] + results.map { DictationLibrarySchema.resultName($0.id) })
    }

    private static func store(_ directory: URL, _ cloud: FakeCloud, window: Duration = window) async throws -> DictationLibraryStore {
        let store = try TestSupport.store(directory, cloud: cloud, chunkBytes: DictationLibrarySchema.chunkBytes, resultWindow: window)
        _ = try await store.refresh()
        return store
    }

    @Test(arguments: [false, true])
    func aDictationReachesCloudInOneWrite(textBeforeSeal: Bool) async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await Self.store(directory, cloud)
        let writer = try await TestSupport.recording(store)
        let everyone = TestSupport.result(for: writer, text: "everyone", delivery: .unfiltered)
        let selected = TestSupport.result(for: writer, text: "mine", delivery: .selected, parent: everyone.id)
        try await store.addResult(everyone)
        if textBeforeSeal { try await store.addResult(selected) }
        let capture = try await writer.finish()
        async let pass = store.publishPending()
        if !textBeforeSeal { try await store.addResult(selected) }
        _ = try await pass
        try await TestSupport.eventually { try await store.status().pendingCaptureCount == 0 }
        #expect(await cloud.createCount == 1)
        #expect(await Set(cloud.createdNames()) == Self.names(capture, [everyone, selected]))
    }

    @Test func aPassWaitsForTheTextOfAFreshRecordingButNotForever() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await Self.store(directory, cloud)
        let older = try await TestSupport.recording(store, seconds: 0.2).finish()
        let plain = TestSupport.result(for: older)
        try await store.addResult(plain)
        await cloud.holdCreate(named: DictationLibrarySchema.captureName(older.id))

        let writer = try await TestSupport.recording(store, seconds: 0.2)
        let capture = try await writer.finish()
        let pass = Task { try await store.publishPending() }
        try await cloud.waitUntilCreateHeld()
        #expect(await cloud.createCount == 0)
        let selected = TestSupport.result(for: writer, text: "ready", delivery: .selected)
        try await store.addResult(selected)
        await cloud.releaseCreate()
        #expect(try await TestSupport.bounded(3) { try await pass.value }.pendingCaptureCount == 0)
        #expect(await cloud.createCount == 2)
        let sent = Self.names(older, [plain]).union(Self.names(capture, [selected]))
        #expect(await Set(cloud.createdNames()) == sent)

        let impatient = try await Self.store(directory.appending(path: "short"), cloud, window: .milliseconds(300))
        let silent = try await TestSupport.recording(impatient, seconds: 0.2).finish()
        let finished = try #require(silent.finishedAt)
        #expect(try await TestSupport.bounded(5) { try await impatient.publishPending() }.pendingCaptureCount == 0)
        #expect(Date.now.timeIntervalSince(finished) >= 0.3)
        #expect(await Set(cloud.createdNames()) == sent.union(Self.names(silent, [])))
    }

    @Test func textStillGoesFirstWhenTheAudioIsLongOrStillRecording() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await Self.store(directory, cloud)
        let recording = try await TestSupport.recording(store)
        let early = TestSupport.result(for: recording, text: "early", delivery: .selected)
        try await store.addResult(early)
        try await TestSupport.eventually { await cloud.createdNames() == [DictationLibrarySchema.resultName(early.id)] }

        let long = try await TestSupport.recording(store, seconds: 120)
        let capture = try await long.finish()
        #expect(try #require(capture.originalByteCount) > DictationLibrarySchema.bundledOriginalBytes)
        let text = TestSupport.result(for: long, text: "long", delivery: .selected)
        await cloud.holdCreate(named: DictationLibrarySchema.chunkName(capture.id, index: 0))
        try await store.addResult(text)
        let pass = Task { try await store.publishPending() }
        try await cloud.waitUntilCreateHeld()
        #expect(await cloud.createdNames().contains(DictationLibrarySchema.resultName(text.id)))
        await cloud.releaseCreate()
        _ = try await pass.value
        #expect(await cloud.createCount == 3)
    }

    @Test(arguments: [false, true])
    func textDoesNotWaitForSlowOrFailingAudio(failing: Bool) async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let sleeper = ManualSleeper()
        let schedule = PublicationSchedule(sleep: { try await sleeper.sleep($0) }, jitter: { 1 }, networkPaths: { AsyncStream { _ in } })
        let store = try TestSupport.store(directory, cloud: cloud, chunkBytes: DictationLibrarySchema.chunkBytes, schedule: schedule, resultWindow: Self.window, textWindow: .milliseconds(200))
        _ = try await store.refresh()
        var captures: [DictationCapture] = []
        var texts: [DictationResultVersion] = []
        for index in 0..<2 {
            let writer = try await TestSupport.recording(store)
            captures.append(try await writer.finish())
            texts.append(TestSupport.result(for: writer, text: "text \(index)", delivery: .selected))
        }
        let chunks = captures.map { DictationLibrarySchema.chunkName($0.id, index: 0) }
        for chunk in chunks {
            if failing { await cloud.failCreate(named: chunk, with: CKError(.networkFailure)) } else { await cloud.holdCreate(named: chunk) }
        }
        for text in texts { try await store.addResult(text) }
        try await TestSupport.eventually {
            sleeper.releaseAll()
            return await Set(cloud.createdNames()) == Set(texts.map { DictationLibrarySchema.resultName($0.id) })
        }

        for chunk in chunks { await cloud.failCreate(named: chunk, with: nil) }
        await cloud.releaseCreate()
        try await TestSupport.eventually {
            sleeper.releaseAll()
            await cloud.releaseCreate()
            return try await store.status().pendingCaptureCount == 0
        }
        #expect(await cloud.createdNames().count == 6)
        #expect(await Set(cloud.createdNames()) == Self.names(captures[0], [texts[0]]).union(Self.names(captures[1], [texts[1]])))
    }

    @Test func aRefusedBatchFallsBackToSingleRecords() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await Self.store(directory, cloud)
        let writer = try await TestSupport.recording(store)
        let capture = try await writer.finish()
        let refused = TestSupport.result(for: writer, text: "refused", delivery: .selected)
        await cloud.failCreate(named: DictationLibrarySchema.resultName(refused.id), with: CKError(.invalidArguments))
        try await store.addResult(refused)
        let status = try await store.publishPending()
        #expect(status.failures.map(\.captureID) == [capture.id])
        #expect(await Set(cloud.createdNames()) == Self.names(capture, []))
        await cloud.failCreate(named: DictationLibrarySchema.resultName(refused.id), with: nil)
        #expect(try await store.publishPending().pendingCaptureCount == 0)
        #expect(await cloud.createdNames().count == 3)
    }

    @Test func aWriteWhoseAnswerWasLostIsNotStoredTwice() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await Self.store(directory, cloud)
        let writer = try await TestSupport.recording(store)
        let selected = TestSupport.result(for: writer, text: "ready", delivery: .selected)
        await cloud.failAfterSavingRecord(named: DictationLibrarySchema.resultName(selected.id))
        try await store.addResult(selected)
        let capture = try await writer.finish()
        try await TestSupport.eventually { await cloud.createdNames().count == 3 }
        try await TestSupport.eventually { (try? await store.publishPending().pendingCaptureCount) == 0 }
        let result = DictationLibrarySchema.resultName(selected.id)
        #expect(await cloud.createAttempts.count { $0 == result } > 1)
        #expect(await cloud.createdNames().count == 3)
        #expect(await Set(cloud.createdNames()) == Self.names(capture, [selected]))
    }

    @Test func deliveriesExplainThemselvesWithoutContentsAndStayBounded() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await Self.store(directory, cloud)
        let writer = try await TestSupport.recording(store)
        try await store.addResult(TestSupport.result(for: writer, text: "made-up-words", delivery: .selected))
        _ = try await writer.finish()
        try await TestSupport.eventually { await store.deliveries().first?.sentAt != nil }
        let sent = try #require(await store.deliveries().first)
        #expect(sent.id == writer.id && sent.savedAt != nil && sent.textSentAt != nil && sent.lastError == nil)

        let reader = try DictationArchive(directory: directory.appending(path: "reader"), capacityBytes: 1 << 30, cloud: cloud)
        try await reader.refresh()
        let received = try #require(await reader.deliveries().first)
        #expect(received.id == writer.id && received.receivedAt != nil && received.textReceivedAt != nil)

        let file = LibraryFiles(root: directory).root.appending(path: DeliveryJournal.file)
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains("made-up-words") && !text.contains("Example") && !text.contains("account-a"))
        _ = consume store
        #expect(try await TestSupport.store(directory, cloud: cloud).deliveries().map(\.id) == [writer.id])

        var journal = DeliveryJournal(root: directory.appending(path: "journal"), capacity: LibraryCapacity(limit: 1))
        let waiting = UUID()
        journal.update([waiting]) { $0.savedAt = Date(timeIntervalSince1970: 1) }
        let delivered = (0..<500).map { _ in UUID() }
        journal.update(delivered) {
            $0.savedAt = Date(timeIntervalSince1970: 2)
            $0.sentAt = $0.savedAt
        }
        #expect(journal.deliveries.count == 500)
        #expect(journal.deliveries.contains { $0.id == waiting })
    }

    @Test func aBatchFailureNamesTheRecordThatCausedIt() throws {
        let records = ["a", "b"].map { DictationLibrarySchema.record(type: DictationLibrarySchema.captureRecordType, name: $0, payload: Data(), hash: "equal") }
        func failure(_ code: CKError.Code) -> CKError {
            CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [records[0].recordID: CKError(.batchRequestFailed), records[1].recordID: CKError(code)]])
        }
        #expect { try CloudKitLibraryCloud.acknowledge(failure(.zoneBusy), for: records) } throws: { ($0 as? CKError)?.code == .zoneBusy }
        #expect { try CloudKitLibraryCloud.acknowledge(failure(.serverRecordChanged), for: records) } throws: { ($0 as? CKError)?.code == .serverRecordChanged }
    }

    @Test func boundedCallsPassAnswersThroughAndEndAtTheirLimit() async throws {
        let cloud = FakeCloud(profile: TestSupport.profile)
        #expect(try await BoundedCloud(cloud: cloud).accountIdentifier() == "account-a")
        await cloud.failAccount(CKError(.notAuthenticated))
        let error = await #expect(throws: CKError.self) { try await BoundedCloud(cloud: cloud).accountIdentifier() }
        #expect(error?.code == .notAuthenticated)
        #expect(BoundedCloud.limit(bytes: 8 * 1_024 * 1_024) == .seconds(602))
        await cloud.holdNextProfileRead()
        await #expect(throws: DictationLibraryError.cloudFailure(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)) {
            try await BoundedCloud(cloud: cloud, sleep: { _ in await cloud.waitUntilProfileReadHeld() }).profile()
        }
        await cloud.releaseProfileRead()
    }
}
