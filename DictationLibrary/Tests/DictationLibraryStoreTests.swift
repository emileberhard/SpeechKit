import CloudKit
import Foundation
import Testing
@testable import DictationLibrary

@Suite struct DictationLibraryStoreTests {
    @Test func aLateRefreshDoesNotUndoASavedPreference() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let session = try #require(store.accountSession())
        await cloud.holdNextProfileRead()
        let refresh = Task { try await store.refresh() }
        await cloud.waitUntilProfileReadHeld()
        var updated = TestSupport.profile
        updated.preferredModel = "model-b"
        updated.languages = ["en"]
        try await store.saveProfile(updated, session: session)
        await cloud.releaseProfileRead()
        #expect(try await refresh.value?.profile == updated)
        #expect(try await store.makePlan(context: .chat, capabilities: TestSupport.capabilities()).effectiveModel == "model-b")
        _ = consume store
        let restarted = try TestSupport.store(directory, cloud: cloud)
        await cloud.failProfile(true)
        #expect(try await restarted.refresh()?.profile == updated)
    }

    @Test func aSavedPreferenceHoldsWhenTheProfileCannotBeFetchedAgain() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let session = try #require(store.accountSession())
        var updated = TestSupport.profile
        updated.preferredModel = "model-b"
        await cloud.failProfile(true)
        try await store.saveProfile(updated, session: session)
        guard case .ready(let snapshot) = await store.profileState() else {
            Issue.record("Expected the saved profile")
            return
        }
        #expect(snapshot.profile == updated)
        _ = consume store
        let restarted = try TestSupport.store(directory, cloud: cloud)
        #expect(try await restarted.refresh()?.profile == updated)
    }

    @Test func aPlanKeepsTheCallersDictionaryWhenARefreshLandsAroundIt() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var uploaded = TestSupport.profile
        uploaded.dictionary = ["Uploaded"]
        let cloud = FakeCloud(profile: uploaded)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let session = try #require(store.accountSession())
        let canonical = ["Uploaded", "Pending"]
        await cloud.holdNextProfileRead()
        let refresh = Task { try await store.refresh() }
        await cloud.waitUntilProfileReadHeld()
        try await store.updateDictionarySnapshot(canonical, session: session)
        let duringRefresh = try await store.makePlan(context: .prose, capabilities: TestSupport.capabilities(), dictionary: canonical)
        await cloud.releaseProfileRead()
        #expect(try await refresh.value?.profile.dictionary == ["Uploaded"])
        #expect(try await store.makePlan(context: .prose, capabilities: TestSupport.capabilities()).dictionary == ["Uploaded"])
        let afterRefresh = try await store.makePlan(context: .prose, capabilities: TestSupport.capabilities(), dictionary: canonical)
        #expect(duringRefresh.dictionary == canonical)
        #expect(afterRefresh.dictionary == canonical)
    }

    @Test func publicStoreCanRecordLocallyWithoutConstructingCloudKit() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try DictationLibraryStore(directory: directory, source: "unsigned-local-test", capacityBytes: 4 * 1_024 * 1_024, containerIdentifier: "iCloud.com.example.Tests")
        let plan = DictationPlan(unverifiedProfile: TestSupport.profile, context: .chat, capabilities: try TestSupport.capabilities())
        _ = try await TestSupport.capture(store: store, plan: plan, seconds: 0.2)
        #expect(try await store.status().heldCaptureCount == 1)
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await store.refresh() }
    }

    @Test func profileStatesStayDistinct() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let capabilities = try TestSupport.capabilities()

        let unconfigured = FakeCloud(profile: nil)
        let store = try TestSupport.store(directory.appending(path: "a"), cloud: unconfigured)
        #expect(await store.profileState() == .unverified)
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await store.makePlan(context: .prose, capabilities: capabilities) }
        #expect(try await store.refresh() == nil)
        #expect(await store.profileState() == .absent)
        await #expect(throws: DictationLibraryError.notConfigured) { try await store.makePlan(context: .prose, capabilities: capabilities) }

        let noAccount = FakeCloud(account: nil)
        let signedOut = try TestSupport.store(directory.appending(path: "b"), cloud: noAccount)
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await signedOut.refresh() }

        let failing = FakeCloud(profile: TestSupport.profile)
        await failing.failProfile(true)
        let offline = try TestSupport.store(directory.appending(path: "c"), cloud: failing)
        do { _ = try await offline.refresh(); Issue.record("refresh should fail") }
        catch DictationLibraryError.cloudFailure {}
        await #expect(throws: DictationLibraryError.profileUnavailable) { try await offline.makePlan(context: .prose, capabilities: capabilities) }

        var disabled = TestSupport.profile
        disabled.archiveEnabled = false
        let optedOut = try TestSupport.store(directory.appending(path: "d"), cloud: FakeCloud(profile: disabled))
        _ = try await optedOut.refresh()
        let disabledPlan = try await optedOut.makePlan(context: .prose, capabilities: capabilities)
        #expect(disabledPlan.dictionary == TestSupport.profile.dictionary)
        #expect(!disabledPlan.archiveEnabled)
        await #expect(throws: DictationLibraryError.archiveDisabled) { try await optedOut.beginCapture(plan: disabledPlan) }
    }

    @Test func terminalPlanNeverRewritesProseAndFallbackIsRecorded() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var profile = TestSupport.profile
        profile.preferredModel = "unavailable-model"
        profile.outputLanguage = "sv"
        let store = try TestSupport.store(directory, cloud: FakeCloud(profile: profile))
        _ = try await store.refresh()
        let terminal = try await store.makePlan(context: .terminal, capabilities: TestSupport.capabilities())
        #expect(terminal.cleanupEnabled == false)
        #expect(terminal.outputLanguage == nil)
        #expect(terminal.usesFallbackModel)
        #expect(terminal.effectiveModel == "model-b")
        #expect(terminal.preferredModel == "unavailable-model")
        let prose = try await store.makePlan(context: .prose, capabilities: TestSupport.capabilities())
        #expect(prose.cleanupEnabled)
        #expect(prose.outputLanguage == "sv")
    }

    @Test func canonicalLocalDictionaryIsAppliedWithoutASecondCloudWriter() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let session = try #require(store.accountSession())
        try await store.updateDictionarySnapshot(["SampleApp", "Example Project"], session: session)
        let plan = try await store.makePlan(context: .chat, capabilities: TestSupport.capabilities())
        #expect(plan.dictionary == ["SampleApp", "Example Project"])
        #expect(await cloud.profileValue?.dictionary == TestSupport.profile.dictionary)
    }

    @Test func explicitResetRecoveryRestoresTheAccountBoundCachedProfile() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let session = try #require(store.accountSession())
        await cloud.setProfile(nil)
        _ = try await store.refresh()
        #expect(await store.profileState() == .absent)
        #expect(try await store.restoreCachedProfile(session: session))
        #expect(await cloud.profileValue?.preferredModel == TestSupport.profile.preferredModel)
    }

    @Test func publicationIsDeterministicAndIdempotentAcrossRestarts() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .prose, capabilities: TestSupport.capabilities()), seconds: 6)
        try await store.addResult(TestSupport.result(for: capture))
        #expect(try await store.status().pendingCaptureCount == 1)

        try await store.publishPending()
        let firstNames = await cloud.records.keys.sorted()
        let firstCreates = await cloud.createCount
        #expect(firstNames.contains { $0.hasPrefix("capture-") })
        #expect(firstNames.filter { $0.hasPrefix("original-") }.count > 1)
        #expect(try await store.status().pendingCaptureCount == 0)

        try await store.publishPending()
        #expect(await cloud.createCount == firstCreates)

        _ = consume store
        let restarted = try await TestSupport.verifiedStore(directory, cloud: cloud)
        try await restarted.publishPending()
        #expect(await cloud.createCount == firstCreates)
        #expect(await cloud.records.keys.sorted() == firstNames)

        try FileManager.default.removeItem(at: directory.appending(path: LibraryFiles(root: directory).partition("account-a").lastPathComponent).appending(path: "\(capture.id.uuidString)/published.json"))
        _ = consume restarted
        let replay = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let status = try await replay.publishPending()
        #expect(status.pendingCaptureCount == 0 && status.failures.isEmpty)
        #expect(await cloud.createCount > firstCreates)
        #expect(await cloud.records.keys.sorted() == firstNames)
    }

    @Test func resultPublishesItsStoredBytes() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .prose, capabilities: TestSupport.capabilities()), seconds: 2)
        let result = TestSupport.result(for: capture)
        try await store.addResult(result)
        let account = try #require(store.accountSession()).accountIdentifier
        let file = LibraryFiles(root: directory).folder(capture.id, account: account).appending(path: "results/\(result.id.uuidString).json")
        let stored = try TestSupport.addingUnknownField(to: file)
        try await store.publishPending()
        #expect(await cloud.payload(named: DictationLibrarySchema.resultName(result.id)) == stored)
    }

    @Test func crashKeepsTheSavedPrefix() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let id: UUID
        do {
            let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
            let plan = try await store.makePlan(context: .chat, capabilities: TestSupport.capabilities())
            var writer: DictationCaptureWriter? = try await store.beginCapture(plan: plan)
            let audio = TestSupport.buffer(seconds: 2)
            try writer?.configure(format: audio.format)
            writer?.append(audio)
            writer?.append(audio)
            id = try #require(writer?.id)
            #expect(throws: POSIXError(.EWOULDBLOCK)) {
                _ = try TestSupport.store(directory, cloud: cloud)
            }
            writer = nil
        }
        let restarted = try await TestSupport.verifiedStore(directory, cloud: cloud)
        async let first = restarted.recoverInterruptedCaptures()
        async let second = restarted.recoverInterruptedCaptures()
        let recovered = try await first + second
        #expect(recovered.count == 1)
        let capture = try #require(recovered.first)
        #expect(capture.id == id)
        #expect(capture.interrupted)
        let sha = try #require(capture.originalSHA256)
        #expect(sha.count == 64)
        #expect(try await restarted.entries().first?.originalURL != nil)
        #expect(try await restarted.recoverInterruptedCaptures().isEmpty)
        try await restarted.publishPending()
        #expect(await cloud.records.keys.contains("capture-\(id.uuidString)"))
    }

    @Test func staleAccountPlanIsRejected() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let plan = try await store.makePlan(context: .prose, capabilities: TestSupport.capabilities())
        await store.accountDidChange()
        await #expect(throws: DictationLibraryError.accountChanged) { try await store.beginCapture(plan: plan) }
        _ = try await store.refresh()
        await #expect(throws: DictationLibraryError.accountChanged) { try await store.beginCapture(plan: plan) }
        let fresh = try await store.makePlan(context: .prose, capabilities: TestSupport.capabilities())
        _ = try await store.beginCapture(plan: fresh)
    }

    @Test func anUnverifiedPlanIsAdoptedByTheNextConfirmedPass() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let unverified = DictationPlan(unverifiedProfile: TestSupport.profile, context: .prose, capabilities: try TestSupport.capabilities())
        let writer = try await store.beginCapture(plan: unverified)
        let audio = TestSupport.buffer(seconds: 1)
        try writer.configure(format: audio.format)
        writer.append(audio)
        try await store.publishPending()
        #expect(await cloud.createCount == 0)
        let capture = try await writer.finish()

        #expect(try await store.ownership(ofCapture: capture.id) == .awaitingVerification)
        #expect(try await store.entries().map(\.id) == [capture.id])
        let waiting = try await store.status()
        #expect(waiting.pendingCaptureCount == 1)
        #expect(waiting.heldCaptureCount == 0)
        try await store.publishPending()
        #expect(try await store.ownership(ofCapture: capture.id) == .current)
        #expect(await cloud.records.keys.contains("capture-\(capture.id.uuidString)"))
    }

    @Test func lateResultStaysWithTheOriginalAccount() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .prose, capabilities: TestSupport.capabilities()))
        try await store.publishPending()

        await cloud.setAccount("account-b")
        await #expect(throws: DictationLibraryError.accountChanged) { try await store.refresh() }
        _ = try await store.refresh()
        #expect(store.accountSession()?.accountIdentifier == "account-b")
        #expect(try await store.ownership(ofCapture: capture.id) == .otherAccount)

        let late = TestSupport.result(for: capture)
        try await store.addResult(late)
        #expect(try await store.entries().isEmpty)
        try await store.publishPending()
        #expect(await cloud.resultRecordNames().isEmpty)

        await cloud.setAccount("account-a")
        await #expect(throws: DictationLibraryError.accountChanged) { try await store.refresh() }
        _ = try await store.refresh()
        try await store.publishPending()
        #expect(await cloud.resultRecordNames() == ["result-\(late.id.uuidString)"])
    }

    @Test func resultVersionsAreImmutable() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await TestSupport.verifiedStore(directory, cloud: FakeCloud(profile: TestSupport.profile))
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .prose, capabilities: TestSupport.capabilities()))
        let id = UUID()
        try await store.addResult(TestSupport.result(for: capture, text: "one", id: id))
        try await store.addResult(TestSupport.result(for: capture, text: "one", id: id))
        await #expect(throws: DictationLibraryError.contentConflict(id.uuidString)) { try await store.addResult(TestSupport.result(for: capture, text: "two", id: id)) }
        #expect(try await store.entry(for: capture.id)?.results.map(\.text) == ["one"])
        await #expect(throws: DictationLibraryError.invalidCapture(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)) {
            try await store.addResult(DictationResultVersion(id: UUID(), captureID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, createdAt: .now, kind: .failure, text: "", model: "m", contextWasUsed: false, parentResultID: nil, plan: capture.plan))
        }
    }

    @Test(arguments: [44_100, 48_000])
    func aLongOriginalIsChargedForItsEncodedSize(_ rate: Int) async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let plan = try await store.makePlan(context: .chat, capabilities: TestSupport.capabilities())
        let writer = try await store.beginCapture(plan: plan)
        let audio = TestSupport.buffer(seconds: 0.02, sampleRate: Double(rate))
        let channel = try #require(audio.floatChannelData?[0])
        for i in 0..<Int(audio.frameLength) { channel[i] = 0.4 * sin(Float(i) * 0.05) }
        try writer.configure(format: audio.format)
        for _ in 0..<6_000 { writer.append(audio) }
        let capture = try await writer.finish()
        let bytes = try Data(contentsOf: writer.originalURL)
        #expect(capture.originalByteCount == Int64(bytes.count))
        #expect(capture.originalSHA256 == LibraryFiles.hash(bytes))
        #expect(try await store.status().usedBytes == LibraryFiles(root: directory).usedBytes())
    }

    @Test(arguments: Array(stride(from: Int64(10_000), through: 97_000, by: 7_919)))
    func aRecordingThatFillsItsStorageIsStillSealed(limit: Int64) async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let plan = DictationPlan(unverifiedProfile: TestSupport.profile, context: .prose, capabilities: try TestSupport.capabilities())
        let id = UUID()
        let folder = directory.appending(path: id.uuidString, directoryHint: .isDirectory)
        let capacity = LibraryCapacity(limit: limit)
        let capture = DictationCapture(formatVersion: 1, id: id, account: nil, source: "test", startedAt: .now, sampleRate: nil, plan: plan, finishedAt: nil,
                                       interrupted: false, originalSHA256: nil, originalByteCount: nil, expectedAccount: nil)
        let writer = try DictationCaptureWriter(capture: capture, folder: folder, capacity: capacity, ownership: nil) { _ in }
        let audio = TestSupport.buffer(seconds: 0.02)
        try writer.configure(format: audio.format)
        for _ in 0..<100 { writer.append(audio) }

        let incomplete = try await #require(throws: IncompleteLibraryCapture.self) { try await writer.finish() }

        guard case DictationLibraryError.capacityExceeded(limit, _)? = incomplete.cause as? DictationLibraryError else {
            Issue.record("unexpected cause \(incomplete.cause)")
            return
        }
        let saved = try LibraryFiles.read(DictationCapture.self, at: folder.appending(path: "capture.json"))
        #expect(saved.originalSHA256 == incomplete.capture.originalSHA256)
        #expect(saved.interrupted)
        #expect(try saved.originalSHA256 == LibraryFiles.hashFile(writer.originalURL))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "journal").path))
        #expect(try capacity.usedBytes == LibraryFiles(root: folder).usedBytes())
    }

    @Test func capacityNeverEvictsUnpublishedOriginals() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud, capacity: 600_000)
        let plan = try await store.makePlan(context: .prose, capabilities: TestSupport.capabilities())
        let first = try await TestSupport.capture(store: store, plan: plan, seconds: 3)
        #expect(try await store.entries().first?.originalURL != nil)

        let writer = try await store.beginCapture(plan: plan)
        let audio = TestSupport.buffer(seconds: 3)
        try writer.configure(format: audio.format)
        for _ in 0..<4 { writer.append(audio) }
        do {
            _ = try await writer.finish()
            Issue.record("the capture should report the capacity failure")
        } catch let incomplete as IncompleteLibraryCapture {
            guard case DictationLibraryError.capacityExceeded(let limit, _)? = incomplete.cause as? DictationLibraryError else {
                Issue.record("unexpected cause \(incomplete.cause)")
                return
            }
            #expect(limit == 600_000)
            #expect(incomplete.capture.originalSHA256 != nil)
        }
        let entries = try await store.entries()
        #expect(entries.count == 2)
        #expect(entries.contains { $0.id == first.id })
        #expect(entries.allSatisfy { $0.originalURL != nil })
    }

    @Test func aLateResultStillPublishesAfterItsOriginalWasReclaimed() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let roomy = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: roomy, plan: roomy.makePlan(context: .prose, capabilities: TestSupport.capabilities()))
        let before = try await roomy.publishPending()

        _ = consume roomy
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud, capacity: before.usedBytes)
        let after = try await store.publishPending()
        #expect(after.usedBytes < before.usedBytes)
        #expect(after.failures.isEmpty)
        let retained = try #require(try await store.entry(for: capture.id))
        #expect(retained.originalURL == nil)

        try await store.addResult(TestSupport.result(for: capture))
        try await store.publishPending()
        #expect(await cloud.resultRecordNames().count == 1)
        #expect(try await store.status().pendingCaptureCount == 0)
    }

    @Test func publicationReleasesTheOldestUploadedOriginalsUntilHalfTheCapacityIsFree() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let otherCloud = FakeCloud(account: "account-b", profile: TestSupport.profile)
        let other = try await TestSupport.verifiedStore(directory, cloud: otherCloud)
        let held = try await TestSupport.capture(store: other, plan: other.makePlan(context: .prose, capabilities: TestSupport.capabilities()))
        _ = consume other
        let roomy = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let plan = try await roomy.makePlan(context: .prose, capabilities: TestSupport.capabilities())
        let oldest = try await TestSupport.capture(store: roomy, plan: plan)
        let newest = try await TestSupport.capture(store: roomy, plan: plan)
        let oldestBytes = try #require(oldest.originalByteCount)
        try #require(newest.originalByteCount != nil)
        try #require(oldestBytes > 8_192)
        let uploaded = try await roomy.publishPending()
        #expect(uploaded.heldCaptureCount == 1)

        let limit = 2 * (uploaded.usedBytes - oldestBytes + 4_096)
        _ = consume roomy
        let tight = try await TestSupport.verifiedStore(directory, cloud: cloud, capacity: limit)
        let status = try await tight.publishPending()
        #expect(status.usedBytes <= limit / 2)
        #expect(status.failures.isEmpty)
        let entries = try await tight.entries()
        let released = try #require(entries.first { $0.id == oldest.id })
        #expect(released.originalURL == nil)
        #expect(entries.first { $0.id == newest.id }?.originalURL != nil)
        #expect(FileManager.default.fileExists(atPath: LibraryFiles(root: directory).folder(held.id, account: "account-b").appending(path: "original.caf").path))
    }

    @Test func publicationNeverReleasesUnacknowledgedOriginals() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let roomy = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let plan = try await roomy.makePlan(context: .prose, capabilities: TestSupport.capabilities())
        let uploaded = try await TestSupport.capture(store: roomy, plan: plan)
        try await roomy.publishPending()
        let pending = try await TestSupport.capture(store: roomy, plan: plan)

        let limit = try await roomy.status().usedBytes / 2
        _ = consume roomy
        let tight = try await TestSupport.verifiedStore(directory, cloud: cloud, capacity: limit)
        await cloud.failCreate(named: DictationLibrarySchema.captureName(pending.id), with: CKError(.invalidArguments))
        let status = try await tight.publishPending()
        #expect(status.failures.map(\.captureID) == [pending.id])
        let entries = try await tight.entries()
        let released = try #require(entries.first { $0.id == uploaded.id })
        #expect(released.originalURL == nil)
        #expect(entries.first { $0.id == pending.id }?.originalURL != nil)
    }

    @Test func originalsICloudNoLongerFullyHasAreKeptAndReportedWhileOthersAreReleased() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let roomy = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let plan = try await roomy.makePlan(context: .prose, capabilities: TestSupport.capabilities())
        let lost = try await TestSupport.capture(store: roomy, plan: plan)
        let held = try await TestSupport.capture(store: roomy, plan: plan)
        let uploaded = try await roomy.publishPending()

        await cloud.removeRecord(named: DictationLibrarySchema.chunkName(lost.id, index: 0))
        _ = consume roomy
        let full = try await TestSupport.verifiedStore(directory, cloud: cloud, capacity: uploaded.usedBytes)
        let status = try await full.publishPending()
        #expect(status.failures.map(\.captureID) == [lost.id])
        #expect(status.failures.first?.error == .cloudOriginalMissing)
        let entries = try await full.entries()
        #expect(entries.first { $0.id == lost.id }?.originalURL != nil)
        let released = try #require(entries.first { $0.id == held.id })
        #expect(released.originalURL == nil)
    }

    @Test func aFailedICloudCheckKeepsOriginalsAndIsReported() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let roomy = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: roomy, plan: roomy.makePlan(context: .prose, capabilities: TestSupport.capabilities()))
        let uploaded = try await roomy.publishPending()

        await cloud.failMissingCheck(true)
        _ = consume roomy
        let full = try await TestSupport.verifiedStore(directory, cloud: cloud, capacity: uploaded.usedBytes)
        await #expect(throws: DictationLibraryError.cloudFailure(domain: CKErrorDomain, code: CKError.serviceUnavailable.rawValue)) { try await full.publishPending() }
        #expect(try await full.status().failures.isEmpty)
        #expect(try await full.entries().first { $0.id == capture.id }?.originalURL != nil)

        await cloud.failMissingCheck(false)
        let recovered = try await full.publishPending()
        #expect(recovered.failures.isEmpty)
        let retained = try #require(try await full.entry(for: capture.id))
        #expect(retained.originalURL == nil)
    }

    @Test func aReseedDuringPublicationReleasesOnlyOriginalsCloudKitHoldsAgain() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let roomy = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let plan = try await roomy.makePlan(context: .prose, capabilities: TestSupport.capabilities())
        let restored = try await TestSupport.capture(store: roomy, plan: plan)
        try await roomy.publishPending()
        let pending = try await TestSupport.capture(store: roomy, plan: plan)

        let limit = try await roomy.status().usedBytes + 4_096
        _ = consume roomy
        let tight = try await TestSupport.verifiedStore(directory, cloud: cloud, capacity: limit)
        await cloud.holdCreate(named: DictationLibrarySchema.captureName(pending.id))
        let publication = Task { try await tight.publishPending() }
        try await cloud.waitUntilCreateHeld()
        await cloud.deleteZone()
        try await tight.reseedPublication(session: #require(tight.accountSession()))
        await cloud.releaseCreate()
        _ = try await publication.value

        let names = await cloud.records.keys
        for capture in [restored, pending] {
            let bytes = try #require(capture.originalByteCount)
            let chunks = (0..<Int((bytes - 1) / 16_384 + 1)).map { DictationLibrarySchema.chunkName(capture.id, index: $0) }
            #expect(Set(chunks + [DictationLibrarySchema.captureName(capture.id)]).isSubset(of: names))
        }
    }

    @Test func reseedUploadsAnOriginalWhoseReleaseWasInterrupted() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .prose, capabilities: TestSupport.capabilities()))
        try await store.publishPending()
        let original = try #require(try await store.entries().first?.originalURL)
        try Data(#"{"releasedAt":0}"#.utf8).write(to: original.deletingLastPathComponent().appending(path: "released.json"))

        await cloud.deleteZone()
        try await store.reseedPublication(session: #require(store.accountSession()))
        let status = try await store.publishPending()
        #expect(status.pendingCaptureCount == 0)
        #expect(await cloud.records.keys.contains(DictationLibrarySchema.chunkName(capture.id, index: 0)))
    }

    @Test func ownershipLookupSeparatesKnownArchiveIDsFromUnknown() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try await TestSupport.verifiedStore(directory, cloud: FakeCloud(profile: TestSupport.profile))
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .prose, capabilities: TestSupport.capabilities()))
        #expect(try await store.ownership(ofCapture: capture.id) == .current)
        #expect(try await store.ownership(ofCapture: UUID()) == .unknown)
    }

    @Test func adoptionResumesAfterTheFolderWasMovedBeforeManifestCommit() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let plan = DictationPlan(unverifiedProfile: TestSupport.profile, context: .chat, capabilities: try TestSupport.capabilities())
        let capture = try await TestSupport.capture(store: store, plan: plan)
        let files = LibraryFiles(root: directory)
        let target = files.folder(capture.id, account: "account-a")
        try FileManager.default.moveItem(at: files.folder(capture.id, account: nil), to: target)
        _ = consume store
        let restarted = try await TestSupport.verifiedStore(directory, cloud: cloud)
        try await restarted.publishPending()
        #expect(try await restarted.ownership(ofCapture: capture.id) == .current)
        #expect(await cloud.records.keys.contains("capture-\(capture.id.uuidString)"))
    }

    @Test func corruptCaptureDoesNotBlockHealthyPublication() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let healthy = try await TestSupport.capture(store: store, plan: store.makePlan(context: .prose, capabilities: TestSupport.capabilities()))
        let badID = UUID()
        let badFolder = LibraryFiles(root: directory).folder(badID, account: "account-a")
        try FileManager.default.createDirectory(at: badFolder, withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: badFolder.appending(path: "capture.json"))
        _ = consume store
        let restarted = try await TestSupport.verifiedStore(directory, cloud: cloud)
        _ = try await restarted.recoverInterruptedCaptures()
        try await restarted.publishPending()
        #expect(await cloud.records.keys.contains("capture-\(healthy.id.uuidString)"))
        let failures = try await restarted.status().failures
        #expect(failures.map(\.captureID) == [badID])
        #expect(FileManager.default.fileExists(atPath: badFolder.path))
    }
    @Test func publishedPayloadsAreNotReopenedAndNewWorkStillPublishes() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let plan = try await store.makePlan(context: .chat, capabilities: TestSupport.capabilities())
        let capture = try await TestSupport.capture(store: store, plan: plan)
        let result = TestSupport.result(for: capture)
        try await store.addResult(result)
        try await store.publishPending()
        let creates = await cloud.createCount
        let folder = LibraryFiles(root: directory).folder(capture.id, account: "account-a")
        try FileManager.default.removeItem(at: folder.appending(path: "original.caf"))
        try Data("already acknowledged".utf8).write(to: folder.appending(path: "results/\(result.id.uuidString).json"))

        _ = consume store
        let restarted = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let published = try await restarted.publishPending()
        #expect(published.pendingCaptureCount == 0)
        #expect(published.failures.isEmpty)
        #expect(await cloud.createCount == creates)
        let late = TestSupport.result(for: capture, text: "late")
        try await restarted.addResult(late)
        let newCapture = try await TestSupport.capture(store: restarted, plan: restarted.makePlan(context: .chat, capabilities: TestSupport.capabilities()))
        let status = try await restarted.publishPending()
        #expect(status.pendingCaptureCount == 0)
        #expect(status.failures.isEmpty)
        #expect(await cloud.records.keys.contains(DictationLibrarySchema.captureName(newCapture.id)))
        #expect(await cloud.resultRecordNames().contains(DictationLibrarySchema.resultName(late.id)))
    }

    @Test func aStatusReadDuringPublicationStillSeesTheCapturePublished() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .chat, capabilities: TestSupport.capabilities()))
        await cloud.holdCreate(named: DictationLibrarySchema.captureName(capture.id))
        let publication = Task { try await store.publishPending() }
        try await cloud.waitUntilCreateHeld()
        #expect(try await store.status().pendingCaptureCount == 1)
        await cloud.releaseCreate()
        #expect(try await publication.value.pendingCaptureCount == 0)
        #expect(try await store.status().pendingCaptureCount == 0)
    }

    @Test func aReseedDuringAnUploadResetsThatCapturesReceipts() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .chat, capabilities: TestSupport.capabilities()))
        _ = try await store.status()
        await cloud.holdCreate(named: DictationLibrarySchema.chunkName(capture.id, index: 0))
        let publication = Task { try await store.publishPending() }
        try await cloud.waitUntilCreateHeld()
        await cloud.deleteZone()
        let reset = try await store.reseedPublication(session: #require(store.accountSession()))
        await cloud.releaseCreate()
        _ = try await publication.value
        #expect(reset == 0)
        #expect(await cloud.records.keys.contains(DictationLibrarySchema.captureName(capture.id)))
    }

    @Test func aRecoveryFailureEndsWhenAdoptionMovesTheFolder() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let plan = DictationPlan(unverifiedProfile: TestSupport.profile, context: .chat, capabilities: try TestSupport.capabilities())
        let capture = try await TestSupport.capture(store: store, plan: plan)
        let manifest = LibraryFiles(root: directory).folder(capture.id, account: nil).appending(path: "capture.json")
        let intact = try Data(contentsOf: manifest)
        try Data("unreadable for now".utf8).write(to: manifest)
        _ = try await store.recoverInterruptedCaptures()
        #expect(try await store.status().failures.map(\.captureID) == [capture.id])
        try intact.write(to: manifest)
        try await store.publishPending()
        #expect(try await store.ownership(ofCapture: capture.id) == .current)
        _ = try await store.recoverInterruptedCaptures()
        #expect(try await store.publishPending().failures.isEmpty)
    }

    @Test func aCaptureFinishedAfterTheIndexLoadedIsPublished() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let writer = try await store.beginCapture(plan: store.makePlan(context: .chat, capabilities: TestSupport.capabilities()))
        #expect(try await store.status().pendingCaptureCount == 0)
        let audio = TestSupport.buffer(seconds: 1)
        try writer.configure(format: audio.format)
        writer.append(audio)
        let capture = try await writer.finish()
        let status = try await store.publishPending()
        #expect(status.pendingCaptureCount == 0)
        #expect(status.failures.isEmpty)
        #expect(await cloud.records.keys.contains(DictationLibrarySchema.captureName(capture.id)))
    }

    @Test func settledCapturesAreReadAgainOnlyAfterReopeningOrAFailedRead() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .chat, capabilities: TestSupport.capabilities()))
        #expect(try await store.publishPending().pendingCaptureCount == 0)
        let manifest = LibraryFiles(root: directory).folder(capture.id, account: "account-a").appending(path: "capture.json")
        let intact = try Data(contentsOf: manifest)
        try Data("changed outside the store".utf8).write(to: manifest)

        let unchanged = try await store.publishPending()
        #expect(unchanged.pendingCaptureCount == 0)
        #expect(unchanged.failures.isEmpty)
        _ = consume store
        let reopened = try await TestSupport.verifiedStore(directory, cloud: cloud)
        #expect(try await reopened.publishPending().failures.map(\.captureID) == [capture.id])

        try intact.write(to: manifest)
        _ = try await reopened.recoverInterruptedCaptures()
        let healed = try await reopened.status()
        #expect(healed.failures.isEmpty)
        #expect(healed.pendingCaptureCount == 0)
    }

    @Test func partialPublicationResumesAtOriginalChunkOffsetsAfterAnUncertainUpload() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let chunkBytes = 1_024
        let store = try TestSupport.store(directory, cloud: cloud, chunkBytes: chunkBytes)
        _ = try await store.refresh()
        let plan = try await store.makePlan(context: .chat, capabilities: TestSupport.capabilities())
        let writer = try await store.beginCapture(plan: plan)
        let audio = TestSupport.buffer(seconds: 1)
        for index in 0..<Int(audio.frameLength) { audio.floatChannelData![0][index] = 0.4 * sin(Float(index) * 0.05) }
        try writer.configure(format: audio.format)
        writer.append(audio)
        let capture = try await writer.finish()
        let original = try Data(contentsOf: writer.originalURL)
        try #require(original.count > 3 * chunkBytes)
        let names = (0..<3).map { DictationLibrarySchema.chunkName(capture.id, index: $0) }
        await cloud.failAfterSavingRecord(named: names[1])

        await #expect(throws: DictationLibraryError.cloudFailure(domain: CKErrorDomain, code: CKError.networkUnavailable.rawValue)) { try await store.publishPending() }
        #expect(try await store.status().pendingCaptureCount == 1)
        #expect(try await store.status().failures.isEmpty)
        let folder = writer.originalURL.deletingLastPathComponent()
        let receipts = try LibraryFiles.read([String].self, at: folder.appending(path: "published.json"))
        #expect(receipts.contains(names[0]))
        #expect(!receipts.contains(names[1]))
        #expect(await cloud.records.keys.contains(names[1]))
        #expect(!receipts.contains(names[2]))
        #expect(await cloud.records.keys.contains(names[2]) == false)

        _ = consume store
        let reopened = try TestSupport.store(directory, cloud: cloud, chunkBytes: chunkBytes)
        _ = try await reopened.refresh()
        let resumed = try await reopened.publishPending()
        #expect(resumed.pendingCaptureCount == 0)
        #expect(resumed.failures.isEmpty)
        let chunkCount = (original.count - 1) / chunkBytes + 1
        #expect(await cloud.createCount == chunkCount + 1)
        let records = await cloud.records
        for index in [1, 2] {
            let record = try #require(records[names[index]])
            let uploaded = try await cloud.originalChunk(record.recordID)
            let expected = original.subdata(in: (index * chunkBytes)..<((index + 1) * chunkBytes))
            #expect(uploaded == expected)
        }
    }

    @Test func failedRecoveryRetriesAndSuccessfulRecoveryIsNotRepeated() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        var capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .chat, capabilities: TestSupport.capabilities()))
        let folder = LibraryFiles(root: directory).folder(capture.id, account: "account-a")
        let manifest = folder.appending(path: "capture.json")
        let expectedHash = try #require(capture.originalSHA256)
        capture.originalSHA256 = nil
        capture.originalByteCount = nil
        let validManifest = try LibraryFiles.encode(capture)
        try Data("invalid".utf8).write(to: manifest)
        _ = consume store
        let restarted = try await TestSupport.verifiedStore(directory, cloud: cloud)
        #expect(try await restarted.recoverInterruptedCaptures().isEmpty)
        #expect(try await restarted.status().failures.map(\.captureID) == [capture.id])
        try validManifest.write(to: manifest)
        let recovered = try await restarted.recoverInterruptedCaptures()
        try #require(recovered.map(\.id) == [capture.id])
        #expect(recovered[0].interrupted)
        #expect(recovered[0].originalSHA256 == expectedHash)
        #expect(try await restarted.entry(for: capture.id)?.originalURL != nil)
        #expect(try await restarted.status().failures.isEmpty)
        try Data("must not reopen a completed recovery".utf8).write(to: manifest)
        #expect(try await restarted.recoverInterruptedCaptures().isEmpty)
        #expect(try await restarted.status().failures.isEmpty)
        try LibraryFiles.write(recovered[0], to: manifest)
        #expect(try await restarted.status().failures.isEmpty)
        #expect(try await restarted.publishPending().pendingCaptureCount == 0)
    }

    @Test(arguments: [false, true])
    func unpublishedOriginalIsValidatedBeforeAnyPublication(wrongByteCount: Bool) async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try await TestSupport.verifiedStore(directory, cloud: cloud)
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .chat, capabilities: TestSupport.capabilities()))
        let original = LibraryFiles(root: directory).folder(capture.id, account: "account-a").appending(path: "original.caf")
        let bytes = try Data(contentsOf: original)
        let manifest = original.deletingLastPathComponent().appending(path: "capture.json")
        if wrongByteCount {
            var invalid = capture
            invalid.originalByteCount = 1
            try LibraryFiles.write(invalid, to: manifest)
        } else {
            var corrupt = bytes
            corrupt[corrupt.count / 2] ^= 0xFF
            try corrupt.write(to: original)
        }
        let failed = try await store.publishPending()
        #expect(failed.pendingCaptureCount == 1)
        #expect(failed.failures.map(\.captureID) == [capture.id])
        #expect(await cloud.createCount == 0)
        try bytes.write(to: original)
        try LibraryFiles.write(capture, to: manifest)
        let retried = try await store.publishPending()
        #expect(retried.pendingCaptureCount == 0)
        #expect(retried.failures.isEmpty)
    }

}
