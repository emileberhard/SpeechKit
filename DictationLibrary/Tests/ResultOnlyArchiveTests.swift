import CloudKit
import Foundation
import Testing
@testable import DictationLibrary

@Suite struct ResultOnlyArchiveTests {
    private actor Projection {
        var entries: [UUID: DictationArchiveEntry] = [:]
        var unpaired: [UUID: DictationResultVersion] = [:]
        var batches = 0
        var pages: [Set<UUID>] = []

        func apply(_ entries: [DictationArchiveEntry], _ unpaired: [DictationResultVersion]) {
            batches += 1
            for entry in entries { self.entries[entry.id] = entry }
            for result in unpaired { self.unpaired[result.id] = result }
        }

        func page(_ ids: Set<UUID>) { pages.append(ids) }
    }

    private struct ReleasedCatalog: Codable {
        struct Entry: Codable {
            var revision: Int64
            var results: Set<UUID>
            var outbox: Set<UUID>
            var hasOriginal: Bool
        }
        var formatVersion = 1
        var generation: UUID
        var revision: Int64
        var byteCount: Int64
        var captures: [UUID: Entry]
    }

    private struct Fixture {
        let directory: URL
        let cloud: FakeCloud
        let store: DictationLibraryStore
        let complete: DictationCapture
        let open: DictationCaptureWriter
        let selected: DictationResultVersion

        init() async throws {
            directory = try TestSupport.temporaryDirectory()
            cloud = FakeCloud(profile: TestSupport.profile)
            store = try await TestSupport.verifiedStore(directory.appending(path: "producer"), cloud: cloud)
            complete = try await TestSupport.capture(store: store, plan: store.makePlan(context: .chat, capabilities: TestSupport.capabilities()), seconds: 0.2)
            try await store.addResult(TestSupport.result(for: complete, text: "complete"))
            try await store.publishPending()
            open = try await TestSupport.recording(store, seconds: 0.5)
            selected = TestSupport.result(for: open, text: "text first", delivery: .selected)
            try await store.addResult(selected)
            let name = DictationLibrarySchema.resultName(selected.id)
            let cloud = cloud
            try await TestSupport.eventually { await cloud.createdNames().contains(name) }
        }

        var archiveRoot: URL { directory.appending(path: "archive") }
        func partition() -> URL { LibraryFiles(root: archiveRoot).partition("account-a") }
    }

    @Test func resultOnlyTextIsDeliveredThenJoinsItsLateCapture() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let archive = try TestSupport.archive(fixture.archiveRoot, cloud: fixture.cloud)
        try await archive.refresh()
        let first = try await archive.changes(since: nil)
        #expect(first.entries.map(\.id) == [fixture.complete.id])
        #expect(first.unpairedResults.map(\.id) == [fixture.selected.id])
        #expect(first.unpairedResults.first?.delivery == .selected)
        #expect(try await archive.entry(for: fixture.open.id) == nil)
        #expect(try await archive.entry(for: fixture.complete.id)?.results.map(\.text) == ["complete"])

        _ = try await fixture.open.finish()
        try await fixture.store.publishPending()
        let projection = Projection()
        let report = try await archive.refresh(onPage: { await projection.page($0) })
        #expect(report.newCaptureCount == 1)
        #expect(await projection.pages.reduce(into: Set<UUID>()) { $0.formUnion($1) } == [fixture.open.id])
        let next = try await archive.changes(since: first.cursor)
        #expect(!next.isComplete)
        #expect(next.entries.map(\.id) == [fixture.open.id])
        #expect(next.entries.first?.results.map(\.id) == [fixture.selected.id])
        #expect(next.unpairedResults.isEmpty)
    }

    @Test func projectionAppliesKeyedBatchesAndSkipsEmptyWork() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let archive = try TestSupport.archive(fixture.archiveRoot, cloud: fixture.cloud)
        try await archive.refresh()
        let session = try #require(fixture.store.accountSession())
        let projection = Projection()
        let cursor = try await archive.projectChanges(since: nil, session: session) { await projection.apply($0, $1) }
        #expect(Set(await projection.entries.keys) == [fixture.complete.id])
        #expect(Set(await projection.unpaired.keys) == [fixture.selected.id])
        let batches = await projection.batches
        #expect(try await archive.projectChanges(since: cursor, session: session) { await projection.apply($0, $1) } == cursor)
        #expect(await projection.batches == batches)
        let other = DictationAccountSession(accountIdentifier: "account-b", epoch: UUID())
        await #expect(throws: DictationLibraryError.accountChanged) { try await archive.projectChanges(since: nil, session: other) { _, _ in } }
    }

    @Test func eachPageIsCheckpointedBeforeTheNextNetworkWait() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        struct Killed: Error {}
        let archive = try TestSupport.archive(fixture.archiveRoot, cloud: fixture.cloud)
        await #expect(throws: Killed.self) { try await archive.refresh(onPage: { _ in throw Killed() }) }
        let partition = fixture.partition()
        #expect(!FileManager.default.fileExists(atPath: partition.appending(path: ArchiveCatalog.dirtyMarker).path))
        let catalog = try PropertyListDecoder().decode(ArchiveCatalog.self, from: Data(contentsOf: partition.appending(path: ArchiveCatalog.file)))
        #expect(!catalog.captures.isEmpty)

        let reopened = try TestSupport.archive(fixture.archiveRoot, cloud: fixture.cloud)
        let resumed = try await reopened.changes(since: DictationCatalogCursor(generation: catalog.generation, revision: 0))
        #expect(!resumed.isComplete)
        try await reopened.refresh()
        let all = try await reopened.changes(since: nil)
        #expect(all.entries.map(\.id) == [fixture.complete.id])
        #expect(all.unpairedResults.map(\.id) == [fixture.selected.id])
    }

    @Test func releasedCatalogsAndStatesRebuildAndDiscoverResultOnlyFolders() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let archive = try TestSupport.archive(fixture.archiveRoot, cloud: fixture.cloud)
        try await archive.refresh()
        let partition = fixture.partition()
        let current = try PropertyListDecoder().decode(ArchiveCatalog.self, from: Data(contentsOf: partition.appending(path: ArchiveCatalog.file)))
        let released = ReleasedCatalog(generation: current.generation, revision: current.revision, byteCount: current.byteCount,
            captures: current.captures.filter(\.value.hasCapture).mapValues { .init(revision: $0.revision, results: $0.results, outbox: $0.outbox, hasOriginal: $0.hasOriginal) })
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(released).write(to: partition.appending(path: ArchiveCatalog.file))

        let reopened = try TestSupport.archive(fixture.archiveRoot, cloud: fixture.cloud)
        let rebuilt = try await reopened.changes(since: DictationCatalogCursor(generation: current.generation, revision: current.revision))
        #expect(rebuilt.isComplete)
        #expect(rebuilt.unpairedResults.map(\.id) == [fixture.selected.id])
        #expect(rebuilt.entries.map(\.id) == [fixture.complete.id])
    }

    @Test func exportNeverCertifiesAnArchiveWithUnpairedResults() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let archive = try TestSupport.archive(fixture.archiveRoot, cloud: fixture.cloud)
        try await archive.refresh()
        _ = try await archive.retainAllOriginals()
        let export = try await archive.export(to: fixture.directory.appending(path: "exports"))
        #expect(!export.manifest.complete)
        #expect(export.manifest.completeness.unpairedResultCaptureIDs == [fixture.open.id])
        #expect(export.manifest.completeness.missingAudioCaptureIDs.isEmpty)
        #expect(export.manifest.completeness.resultCount == 2)
        let path = "captures/\(fixture.open.id.uuidString)/results/\(fixture.selected.id.uuidString).json"
        #expect(export.manifest.files.contains { $0.path == path })
        #expect(FileManager.default.fileExists(atPath: export.directory.appending(path: path).path))

        _ = try await fixture.open.finish()
        try await fixture.store.publishPending()
        try await archive.refresh()
        _ = try await archive.retainAllOriginals()
        let certified = try await archive.export(to: fixture.directory.appending(path: "exports"))
        #expect(certified.manifest.complete)
        #expect(certified.manifest.completeness.unpairedResultCaptureIDs == [])
        let another = try await TestSupport.recording(fixture.store)
        let pending = TestSupport.result(for: another, text: "waiting", delivery: .selected)
        try await fixture.store.addResult(pending)
        try await TestSupport.eventually { await fixture.cloud.createdNames().contains(DictationLibrarySchema.resultName(pending.id)) }
        try await archive.refresh()
        for _ in 0..<2 {
            let incomplete = try await archive.export(to: fixture.directory.appending(path: "exports"))
            #expect(!incomplete.manifest.complete)
        }
        #expect(FileManager.default.fileExists(atPath: certified.directory.path))
    }

    @Test func reseedRestoresUnpairedResultsAndUploadsAudioBeforeItsCapture() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let archive = try TestSupport.archive(fixture.archiveRoot, cloud: fixture.cloud)
        try await archive.refresh()
        _ = try await archive.retainAllOriginals()
        let empty = FakeCloud(profile: TestSupport.profile)
        let restoring = try TestSupport.archive(fixture.archiveRoot, cloud: empty)
        let session = try #require(fixture.store.accountSession())
        let report = try await restoring.reseedPublication(session: session)
        #expect(report.unpairedResultCaptureIDs == [fixture.open.id])
        #expect(report.captureCount == 1 && report.originalCount == 1 && report.resultCount == 2)
        let names = await empty.createdNames()
        let capture = try #require(names.firstIndex(of: DictationLibrarySchema.captureName(fixture.complete.id)))
        #expect(names[..<capture].allSatisfy { $0.hasPrefix("original-\(fixture.complete.id.uuidString)") })
        #expect(!names[..<capture].isEmpty)
        #expect(names.contains(DictationLibrarySchema.resultName(fixture.selected.id)))
    }

    @Test func eachReaderRepairsAMissedCaptureForUnpairedResultsOnce() async throws {
        let fixture = try await Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let archive = try TestSupport.archive(fixture.archiveRoot, cloud: fixture.cloud)
        try await archive.refresh()
        _ = try await fixture.open.finish()
        try await fixture.store.publishPending()
        await fixture.cloud.hideFromChanges(DictationLibrarySchema.captureName(fixture.open.id))
        try await archive.refresh()
        #expect(try await archive.entry(for: fixture.open.id) == nil)

        let reopened = try TestSupport.archive(fixture.archiveRoot, cloud: fixture.cloud)
        let projection = Projection()
        let report = try await reopened.refresh(onPage: { await projection.page($0) })
        #expect(report.newCaptureCount == 1)
        #expect(await projection.pages.first == [fixture.open.id])
        #expect(try await reopened.entry(for: fixture.open.id)?.results.map(\.id) == [fixture.selected.id])
    }
}
