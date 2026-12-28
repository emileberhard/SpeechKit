import CloudKit
import Foundation
import Testing
@testable import DictationLibrary

@Suite struct DictationArchiveTests {
    private struct Fixture {
        let directory: URL
        let cloud: FakeCloud
        let capture: DictationCapture
        let originalBytes: Data
        let archive: DictationArchive

        init() async throws {
            directory = try TestSupport.temporaryDirectory()
            cloud = FakeCloud(profile: TestSupport.profile)
            let store = try await TestSupport.verifiedStore(directory.appending(path: "producer"), cloud: cloud)
            capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .prose, capabilities: TestSupport.capabilities()), seconds: 2)
            try await store.addResult(TestSupport.result(for: capture, text: "raw"))
            try await store.publishPending()
            let original = try #require(try await store.entries().first?.originalURL)
            originalBytes = try Data(contentsOf: original)
            archive = try TestSupport.archive(directory.appending(path: "archive"), cloud: cloud)
        }
    }

    @Test func metadataCatchUpDownloadsNoAudioBytes() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let report = try await fixture.archive.refresh()
        #expect(report.newCaptureCount == 1)
        #expect(report.newResultCount == 1)
        #expect(report.problems.isEmpty)
        #expect(await fixture.cloud.assetBytesDelivered == 0)
        #expect(await fixture.cloud.chunkFetches == 0)
        let requested = await fixture.cloud.requestedKeys
        #expect(requested.count > 1)
        #expect(requested.allSatisfy { Set($0) == ["payload", "contentHash"] })
        let entry = try #require(try await fixture.archive.entries().first)
        #expect(entry.originalURL == nil)
        #expect(entry.results.map(\.text) == ["raw"])
        let again = try await fixture.archive.refresh()
        #expect(again.newCaptureCount == 0 && again.newResultCount == 0)
    }

    @Test func malformedOrConflictingRecordsAreIsolatedAndReported() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let name = DictationLibrarySchema.captureName(fixture.capture.id)
        let valid = try #require(await fixture.cloud.records[name])
        await fixture.cloud.replaceRecord(CKRecord(recordType: valid.recordType, recordID: valid.recordID))
        let report = try await fixture.archive.refresh()
        #expect(report.problems == ["\(name) invalidRecord"])
        #expect(try await fixture.archive.entries().isEmpty)
        let incomplete = try await fixture.archive.export(to: fixture.directory.appending(path: "exports"))
        #expect(incomplete.manifest.freshness.catchUpReachedEnd)
        #expect(!incomplete.manifest.complete)

        let producer = try await TestSupport.verifiedStore(fixture.directory.appending(path: "producer"), cloud: fixture.cloud)
        let healthy = try await TestSupport.capture(store: producer, plan: producer.makePlan(context: .chat, capabilities: TestSupport.capabilities()), seconds: 0.2)
        try await producer.publishPending()
        let healthyName = DictationLibrarySchema.captureName(healthy.id)
        let stored = try #require(await fixture.cloud.payload(named: healthyName))
        let replica = try TestSupport.archive(fixture.directory.appending(path: "second"), cloud: fixture.cloud)
        await fixture.cloud.replaceRecord(valid)
        try await replica.refresh()
        var changed = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
        changed["fieldFromNewerBuild"] = "different bytes"
        let conflicting = try JSONSerialization.data(withJSONObject: changed, options: [.sortedKeys])
        await fixture.cloud.modifyRecord(DictationLibrarySchema.record(type: DictationLibrarySchema.captureRecordType, name: healthyName, payload: conflicting, hash: LibraryFiles.hash(conflicting)))
        let later = try await TestSupport.capture(store: producer, plan: producer.makePlan(context: .chat, capabilities: TestSupport.capabilities()), seconds: 0.2)
        try await producer.publishPending()
        let conflicted = try await replica.refresh()
        #expect(conflicted.problems == ["\(healthyName) contentConflict"])
        #expect(conflicted.newCaptureCount == 1)
        let ids = Set(try await replica.entries().map(\.id))
        #expect(ids == [fixture.capture.id, healthy.id, later.id])
        let kept = LibraryFiles(root: fixture.directory.appending(path: "second")).partition("account-a").appending(path: "captures/\(healthy.id.uuidString)/capture.json")
        #expect(try Data(contentsOf: kept) == stored)
    }

    @Test func recordsSkippedAsProblemsAreRecoveredByTheNextLaunch() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let name = DictationLibrarySchema.captureName(fixture.capture.id)
        let valid = try #require(await fixture.cloud.records[name])
        await fixture.cloud.replaceRecord(CKRecord(recordType: valid.recordType, recordID: valid.recordID))
        #expect(try await fixture.archive.refresh().problems == ["\(name) invalidRecord"])
        let cursor = try await fixture.archive.changes(since: nil).cursor
        await fixture.cloud.replaceRecord(valid)
        let sameLaunch = try await fixture.archive.refresh()
        #expect(sameLaunch.problems == ["\(name) invalidRecord"])
        #expect(try await fixture.archive.changes(since: cursor).entries.isEmpty)

        let relaunched = try TestSupport.archive(fixture.directory.appending(path: "archive"), cloud: fixture.cloud)
        let recovered = try await relaunched.refresh()
        #expect(recovered.problems.isEmpty)
        #expect(recovered.newCaptureCount == 1)
        let delta = try await relaunched.changes(since: cursor)
        #expect(!delta.isComplete)
        #expect(delta.entries.map(\.id) == [fixture.capture.id])
        #expect(delta.entries.first?.results.map(\.text) == ["raw"])
        #expect(await fixture.cloud.fetchedRecordNames == [[name]])
    }

    @Test func refreshDeliversOnlyChangedEntriesAgainstTheCatalog() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try await fixture.archive.refresh()
        let initial = try await fixture.archive.changes(since: nil)
        #expect(initial.isComplete)
        #expect(initial.entries.map(\.id) == [fixture.capture.id])

        let root = fixture.directory.appending(path: "archive")
        let catalog = LibraryFiles(root: root).partition("account-a").appending(path: ArchiveCatalog.file)
        let catalogStamp = try FileManager.default.attributesOfItem(atPath: catalog.path)[.modificationDate] as? Date
        try await fixture.archive.refresh()
        let idle = try await fixture.archive.changes(since: initial.cursor)
        #expect(!idle.isComplete)
        #expect(idle.entries.isEmpty)
        #expect(idle.cursor == initial.cursor)
        #expect(try FileManager.default.attributesOfItem(atPath: catalog.path)[.modificationDate] as? Date == catalogStamp)

        let session = try await producerSession(fixture)
        let local = TestSupport.result(for: fixture.capture, text: "again", kind: .cleanup)
        try await fixture.archive.addResult(local, session: session)
        let added = try await fixture.archive.changes(since: idle.cursor)
        #expect(added.entries.map(\.id) == [fixture.capture.id])
        #expect(added.entries.first?.results.map(\.id).contains(local.id) == true)

        try await fixture.archive.publishPendingResults(session: session)
        try await fixture.archive.refresh()
        #expect(try await fixture.archive.changes(since: added.cursor).entries.isEmpty)

        let producer = try await TestSupport.verifiedStore(fixture.directory.appending(path: "producer"), cloud: fixture.cloud)
        let newer = try await TestSupport.capture(store: producer, plan: producer.makePlan(context: .chat, capabilities: TestSupport.capabilities()), seconds: 0.2)
        try await producer.publishPending()
        try await fixture.archive.refresh()
        let arrived = try await fixture.archive.changes(since: added.cursor)
        #expect(arrived.entries.map(\.id) == [newer.id])

        _ = try await fixture.archive.original(for: fixture.capture.id)
        let downloaded = try await fixture.archive.changes(since: arrived.cursor)
        #expect(downloaded.entries.map(\.id) == [fixture.capture.id])
        #expect(downloaded.entries.first?.originalURL != nil)
    }

    @Test func aReplicaWithoutAUsableCatalogIsRebuiltWithItsByteCount() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try await fixture.archive.refresh()
        _ = try await fixture.archive.retainAllOriginals()
        let cursor = try await fixture.archive.changes(since: nil).cursor
        let root = fixture.directory.appending(path: "archive")
        let partition = LibraryFiles(root: root).partition("account-a")

        try FileManager.default.removeItem(at: partition.appending(path: ArchiveCatalog.file))
        let rebuilt = try TestSupport.archive(root, cloud: fixture.cloud)
        let full = try await rebuilt.changes(since: cursor)
        #expect(full.isComplete)
        #expect(full.entries.map(\.id) == [fixture.capture.id])
        #expect(full.entries.first?.originalURL != nil)
        #expect(full.entries.first?.results.count == 1)
        #expect(try await rebuilt.changes(since: full.cursor).entries.isEmpty)

        let session = try await producerSession(fixture)
        let olderBuildResult = TestSupport.result(for: fixture.capture, text: "written by an older build", kind: .cleanup)
        let outbox = partition.appending(path: "captures/\(fixture.capture.id.uuidString)/outbox")
        try FileManager.default.createDirectory(at: outbox, withIntermediateDirectories: true)
        try LibraryFiles.encode(olderBuildResult).write(to: outbox.appending(path: "\(olderBuildResult.id.uuidString).json"))
        var legacyState = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: partition.appending(path: "state.json"))) as? [String: Any])
        legacyState["catalog"] = nil
        try JSONSerialization.data(withJSONObject: legacyState).write(to: partition.appending(path: "state.json"))

        let reopened = try TestSupport.archive(root, cloud: fixture.cloud)
        let afterOlderBuild = try await reopened.changes(since: full.cursor)
        #expect(afterOlderBuild.isComplete)
        #expect(afterOlderBuild.entries.first?.results.map(\.id).contains(olderBuildResult.id) == true)
        try await reopened.publishPendingResults(session: session)
        #expect(await fixture.cloud.resultRecordNames().contains(DictationLibrarySchema.resultName(olderBuildResult.id)))

    }

    @Test func aFullReplicaKeepsNewTextAndStillCatchesUp() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let session = try await producerSession(fixture)
        try await fixture.archive.refresh()
        let root = fixture.directory.appending(path: "archive")
        let full = try TestSupport.archive(root, cloud: fixture.cloud, capacity: LibraryFiles(root: root).usedBytes())
        let retranscription = TestSupport.result(for: fixture.capture, text: "again", kind: .cleanup)
        try await full.addResult(retranscription, session: session)
        let producer = try await TestSupport.verifiedStore(fixture.directory.appending(path: "other"), cloud: fixture.cloud)
        let newer = try await TestSupport.capture(store: producer, plan: producer.makePlan(context: .chat, capabilities: TestSupport.capabilities()), seconds: 0.2)
        try await producer.publishPending()

        #expect(try await full.refresh().newCaptureCount == 1)

        let entries = try await full.entries()
        #expect(Set(entries.map(\.id)) == [fixture.capture.id, newer.id])
        #expect(entries.first { $0.id == fixture.capture.id }?.results.map(\.id).contains(retranscription.id) == true)
        #expect(try await full.retainAllOriginals().capacityExceeded)
    }

    @Test func oneRefusedResultDoesNotHoldUpTheOthers() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let session = try await producerSession(fixture)
        try await fixture.archive.refresh()
        let results = (0..<8).map { TestSupport.result(for: fixture.capture, text: "version \($0)", kind: .cleanup) }
        for result in results { try await fixture.archive.addResult(result, session: session) }
        let names = results.map { DictationLibrarySchema.resultName($0.id) }
        for name in names.prefix(4) { await fixture.cloud.failCreate(named: name, with: CKError(.invalidArguments)) }

        await #expect(throws: DictationLibraryError.cloudFailure(domain: CKErrorDomain, code: CKError.Code.invalidArguments.rawValue)) {
            try await fixture.archive.publishPendingResults(session: session)
        }
        let sent = await fixture.cloud.resultRecordNames()
        #expect(Set(names.suffix(4)).isSubset(of: sent))

        for name in names.prefix(4) { await fixture.cloud.failCreate(named: name, with: nil) }
        try await fixture.archive.publishPendingResults(session: session)
        let all = await fixture.cloud.resultRecordNames()
        #expect(Set(names).isSubset(of: all))
    }

    @Test func tamperedAudioIsRejectedAndLeavesNoFile() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try await fixture.archive.refresh()
        await fixture.cloud.corrupt(true)
        await #expect(throws: DictationLibraryError.contentConflict(fixture.capture.id.uuidString)) { try await fixture.archive.original(for: fixture.capture.id) }
        let entry = try #require(try await fixture.archive.entry(for: fixture.capture.id))
        #expect(entry.originalURL == nil)
        await fixture.cloud.corrupt(false)
        _ = try await fixture.archive.original(for: fixture.capture.id)
    }

    @Test func replicaCapacityIsReportedNotExceeded() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try await fixture.archive.refresh()
        let root = fixture.directory.appending(path: "archive")
        let limit = try LibraryFiles(root: root).usedBytes() + Int64(fixture.originalBytes.count) - 1
        let small = try TestSupport.archive(root, cloud: fixture.cloud, capacity: limit)
        let report = try await small.retainAllOriginals()
        #expect(report.capacityExceeded)
        #expect(report.fetchedCount == 0)
        #expect(await fixture.cloud.chunkFetches == 0)
        let entry = try #require(try await small.entry(for: fixture.capture.id))
        #expect(entry.originalURL == nil)
    }

    @Test func missingOriginalsAreRetainedConcurrently() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let producer = try await TestSupport.verifiedStore(fixture.directory.appending(path: "producer"), cloud: fixture.cloud)
        let second = try await TestSupport.capture(store: producer, plan: producer.makePlan(context: .chat, capabilities: TestSupport.capabilities()), seconds: 0.2)
        try await producer.publishPending()
        try await fixture.archive.refresh()

        await fixture.cloud.holdChunkFetches(untilConcurrent: 2)
        let watchdog = Task {
            try await Task.sleep(for: .seconds(10))
            await fixture.cloud.releaseChunkFetches()
            Issue.record("Originals were fetched one at a time")
        }
        let report = try await fixture.archive.retainAllOriginals()
        watchdog.cancel()

        #expect(report.fetchedCount == 2)
        #expect(report.failures.isEmpty && !report.capacityExceeded)
        for id in [fixture.capture.id, second.id] {
            #expect(try await fixture.archive.entry(for: id)?.originalURL != nil)
        }
    }

    @Test func overlappingOriginalRequestsShareOneVerifiedDownload() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try await fixture.archive.refresh()
        let urls = try await withThrowingTaskGroup(of: URL.self) { group in
            for _ in 0..<12 {
                group.addTask { try await fixture.archive.original(for: fixture.capture.id) }
            }
            var urls: [URL] = []
            for try await url in group { urls.append(url) }
            return urls
        }
        #expect(urls.count == 12)
        #expect(Set(urls).count == 1)
        #expect(try Data(contentsOf: #require(urls.first)) == fixture.originalBytes)
        let chunks = (fixture.originalBytes.count + 16_383) / 16_384
        try #require(chunks > 1)
        #expect(await fixture.cloud.chunkFetches == chunks)
        #expect(try await fixture.archive.original(for: fixture.capture.id) == urls.first)
        #expect(await fixture.cloud.chunkFetches == chunks)
    }

    @Test func exportIsSealedCompleteAndHardLinked() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let exports = fixture.directory.appending(path: "exports")
        try await fixture.archive.refresh()

        let partial = try await fixture.archive.export(to: exports)
        #expect(partial.manifest.complete == false)
        #expect(partial.manifest.completeness.missingAudioCaptureIDs == [fixture.capture.id])

        let parent = partial.directory.deletingLastPathComponent()
        let unrelated = parent.appending(path: ".staging-other")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        do {
            let active = try DictationExportStaging(in: parent)
            await #expect(throws: POSIXError(.EWOULDBLOCK)) { try await fixture.archive.export(to: exports) }
            #expect(FileManager.default.fileExists(atPath: active.directory.path))
        }
        let replica = try await fixture.archive.retainAllOriginals()
        #expect(replica.fetchedCount == 1)
        let export = try await fixture.archive.export(to: exports)
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        try FileManager.default.removeItem(at: unrelated)
        let manifest = export.manifest
        #expect(manifest.complete)
        #expect(manifest.formatVersion == 1)
        #expect(manifest.freshness.catchUpReachedEnd)
        #expect(manifest.completeness.captureCount == 1 && manifest.completeness.resultCount == 1 && manifest.completeness.audioPresentCount == 1)
        #expect(export.directory.deletingLastPathComponent().lastPathComponent == manifest.account.hash)
        #expect(!export.directory.lastPathComponent.hasPrefix("."))

        let audio = try #require(manifest.files.first { $0.path.hasSuffix("original.caf") })
        #expect(audio.sha256 == fixture.capture.originalSHA256)
        #expect(audio.byteCount == fixture.capture.originalByteCount)
        for file in manifest.files {
            let url = export.directory.appending(path: file.path)
            #expect(try LibraryFiles.hashFile(url) == file.sha256)
            #expect(Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1) == file.byteCount)
        }
        #expect(manifest.files.map(\.path).contains("captures/\(fixture.capture.id.uuidString)/capture.json"))
        let onDisk = try LibraryFiles.read(DictationExportManifest.self, at: export.directory.appending(path: "manifest.json"))
        #expect(onDisk.files == manifest.files && onDisk.complete == manifest.complete && onDisk.account == manifest.account && onDisk.completeness == manifest.completeness)
        #expect(abs(onDisk.createdAt.timeIntervalSince(manifest.createdAt)) < 0.001)

        let source = try #require(try await fixture.archive.entries().first?.originalURL)
        let linked = try FileManager.default.attributesOfItem(atPath: export.directory.appending(path: audio.path).path)[.systemFileNumber] as? Int
        let original = try FileManager.default.attributesOfItem(atPath: source.path)[.systemFileNumber] as? Int
        let inode = try #require(linked)
        #expect(inode == original)

        _ = try await fixture.archive.export(to: exports)
        _ = try await fixture.archive.export(to: exports)
        let sealed = try FileManager.default.contentsOfDirectory(atPath: export.directory.deletingLastPathComponent().path)
        #expect(sealed.count == 2)
        #expect(sealed.allSatisfy { !$0.hasPrefix(".") })
    }

    @Test func cloudZoneDeletionRequiresDecisionAndKeepsTheReplica() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try await fixture.archive.refresh()
        _ = try await fixture.archive.retainAllOriginals()
        await fixture.cloud.deleteZone()
        await #expect(throws: DictationLibraryError.cloudDeletedRequiresDecision) { try await fixture.archive.refresh() }
        #expect(try await fixture.archive.entries().first?.originalURL != nil)
        let export = try await fixture.archive.export(to: fixture.directory.appending(path: "exports"))
        #expect(export.manifest.freshness.catchUpReachedEnd == false)
        #expect(export.manifest.complete == false)
    }

    @Test func explicitReseedRestoresOriginalsAndVersionsFromTheFullReplica() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try await fixture.archive.refresh()
        _ = try await fixture.archive.retainAllOriginals()
        let session = try await producerSession(fixture)
        await fixture.cloud.deleteZone()
        let restored = try await fixture.archive.reseedPublication(session: session)
        #expect(restored.captureCount == 1)
        #expect(restored.resultCount == 1)
        #expect(restored.originalCount == 1)
        #expect(restored.missingOriginalCaptureIDs.isEmpty)
        #expect(await fixture.cloud.records.keys.contains("capture-\(fixture.capture.id.uuidString)"))
        #expect(await fixture.cloud.resultRecordNames().count == 1)
    }

    @Test func accountSwitchUsesAnotherReplicaPartition() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try await fixture.archive.refresh()
        await fixture.cloud.setAccount("account-b")
        #expect(try await fixture.archive.entries().isEmpty)
        await fixture.cloud.setAccount("account-a")
        #expect(try await fixture.archive.entries().count == 1)
        await fixture.cloud.setAccount(nil)
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await fixture.archive.refresh() }
    }

    @Test func satelliteCaptureReceivesNewResultsWithoutDuplicatingTheOriginal() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let session = try await producerSession(fixture)
        try await fixture.archive.refresh()
        let createsBefore = await fixture.cloud.createCount
        let retranscription = TestSupport.result(for: fixture.capture, text: "again", kind: .cleanup)
        try await fixture.archive.addResult(retranscription, session: session)
        try await fixture.archive.publishPendingResults(session: session)
        #expect(await fixture.cloud.createCount == createsBefore + 1)
        #expect(await fixture.cloud.resultRecordNames().count == 2)
        try await fixture.archive.addResult(retranscription, session: session)
        try await fixture.archive.publishPendingResults(session: session)
        #expect(await fixture.cloud.createCount == createsBefore + 1)
        #expect(try await fixture.archive.entries().first?.results.count == 2)

        let report = try await fixture.archive.refresh()
        #expect(report.newResultCount == 0)
        #expect(try await fixture.archive.entries().first?.results.count == 2)

        await #expect(throws: DictationLibraryError.contentConflict(retranscription.id.uuidString)) {
            try await fixture.archive.addResult(TestSupport.result(for: fixture.capture, text: "changed", kind: .cleanup, id: retranscription.id), session: session)
        }
        await #expect(throws: DictationLibraryError.invalidCapture(UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)) {
            try await fixture.archive.addResult(DictationResultVersion(id: UUID(), captureID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, createdAt: .now, kind: .failure, text: "", model: "m", contextWasUsed: false, parentResultID: nil, plan: fixture.capture.plan), session: session)
        }
    }

    @Test func pendingResultPublishesItsStoredBytes() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let session = try await producerSession(fixture)
        try await fixture.archive.refresh()
        let result = TestSupport.result(for: fixture.capture, text: "again", kind: .cleanup)
        try await fixture.archive.addResult(result, session: session)
        let folder = LibraryFiles(root: fixture.directory.appending(path: "archive")).partition(session.accountIdentifier).appending(path: "captures/\(fixture.capture.id.uuidString)")
        let stored = try TestSupport.addingUnknownField(to: folder.appending(path: "outbox/\(result.id.uuidString).json"))
        try await fixture.archive.publishPendingResults(session: session)
        #expect(await fixture.cloud.payload(named: DictationLibrarySchema.resultName(result.id)) == stored)
        #expect(try Data(contentsOf: folder.appending(path: "results/\(result.id.uuidString).json")) == stored)
    }

    @Test func resultForAnotherVerifiedAccountIsRefused() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let session = try await producerSession(fixture)
        try await fixture.archive.refresh()
        await fixture.cloud.setAccount("account-b")
        let before = await fixture.cloud.createCount
        let result = TestSupport.result(for: fixture.capture)
        try await fixture.archive.addResult(result, session: session)
        await #expect(throws: DictationLibraryError.accountChanged) { try await fixture.archive.publishPendingResults(session: session) }
        #expect(await fixture.cloud.createCount == before)
        await fixture.cloud.setAccount("account-a")
        #expect(try await fixture.archive.entries().first?.results.contains(where: { $0.id == result.id }) == true)
    }

    private func producerSession(_ fixture: Fixture) async throws -> DictationAccountSession {
        let store = try await TestSupport.verifiedStore(fixture.directory.appending(path: "session"), cloud: fixture.cloud)
        return try #require(store.accountSession())
    }
}
