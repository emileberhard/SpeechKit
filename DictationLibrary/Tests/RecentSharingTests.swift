import CloudKit
import Foundation
import Testing
@testable import DictationLibrary

@Suite struct RecentSharingTests {
    private struct Pair {
        let directory: URL
        let container: URL
        let group: String
        let cloud: FakeCloud
        let publisher: DictationLibraryStore
        let reader: DictationLibraryStore

        init(profile: DictationProfile = TestSupport.profile) async throws {
            directory = try TestSupport.temporaryDirectory()
            container = directory.appending(path: "group", directoryHint: .isDirectory)
            group = "group.test.\(UUID().uuidString)"
            cloud = FakeCloud(profile: profile)
            publisher = try Self.store(directory.appending(path: "remotecoder"), source: "remotecoder", cloud: cloud, sharing: .publisher(groupIdentifier: group, environment: "Development"), container: container)
            reader = try Self.store(directory.appending(path: "mumla"), source: "mumla", cloud: cloud, sharing: .reader(groupIdentifier: group, environment: "Development"), container: container)
            _ = try await publisher.refresh()
            _ = try await reader.refresh()
        }

        static func store(_ directory: URL, source: String, cloud: FakeCloud, sharing: DictationRecentSharing, container: URL) throws -> DictationLibraryStore {
            try DictationLibraryStore(directory: directory, source: source, capacityBytes: 256 * 1_024 * 1_024, cloud: cloud, chunkBytes: 16 * 1_024, recent: sharing, recentGroupContainer: container)
        }

        func reopenedReader() throws -> DictationLibraryStore {
            let snapshot = directory.appending(path: "reopened")
            try FileManager.default.copyItem(at: directory.appending(path: "mumla"), to: snapshot)
            return try Self.store(snapshot, source: "mumla", cloud: cloud, sharing: .reader(groupIdentifier: group, environment: "Development"), container: container)
        }

        func lease() async throws -> DictationAccountSession { try #require(await reader.confirmedSession()) }

        func recent() async throws -> [RecentDictation] { try await reader.recentDictations(session: lease()) }

        var groupFiles: RecentGroup { RecentGroup(.reader(groupIdentifier: group, environment: "Development"), container: container)! }
    }

    private static func profile(archiveEnabled: Bool) -> DictationProfile {
        var profile = TestSupport.profile
        profile.archiveEnabled = archiveEnabled
        return profile
    }

    @Test func selectedTextArrivesBeforeAudioWithoutCloudUploads() async throws {
        let pair = try await Pair()
        defer { try? FileManager.default.removeItem(at: pair.directory) }
        await pair.cloud.failCreates(CKError(.networkUnavailable))
        let writer = try await TestSupport.recording(pair.publisher)
        let selected = TestSupport.result(for: writer, text: "  hello\nworld ", delivery: .selected)
        try await pair.publisher.addResult(selected)
        try await TestSupport.eventually { try await pair.recent().first?.result?.id == selected.id }
        let text = try #require(try await pair.recent().first)
        #expect(text.captureID == writer.id && text.source == "remotecoder" && text.audio == nil)
        #expect(text.result?.text == "  hello\nworld " && text.result?.model == "model-a")

        let capture = try await writer.finish()
        try await TestSupport.eventually { try await pair.recent().first?.audio != nil }
        let audio = try #require(try await pair.recent().first?.audio)
        #expect(audio == RecentDictationAudio(byteCount: try #require(capture.originalByteCount), sha256: try #require(capture.originalSHA256)))
        let destination = pair.directory.appending(path: "export.caf")
        #expect(try await pair.reader.copyRecentOriginal(for: capture.id, to: destination, session: pair.lease()))
        #expect(try LibraryFiles.hashFile(destination) == capture.originalSHA256)
        #expect(try await pair.reader.copyRecentOriginal(for: UUID(), to: destination, session: pair.lease()) == false)

        let manifest = try String(contentsOf: pair.groupFiles.partition("account-a").appending(path: "manifest.json"), encoding: .utf8)
        #expect(!manifest.contains("plan") && !manifest.contains("Example") && !manifest.contains("account-a"))
        #expect(await pair.cloud.createdNames().isEmpty)
    }

    @Test func onlyTheSelectedChildIsSharedAndAnEmptyChildSharesNoText() async throws {
        let pair = try await Pair()
        defer { try? FileManager.default.removeItem(at: pair.directory) }
        let writer = try await TestSupport.recording(pair.publisher)
        let raw = TestSupport.result(for: writer, text: "everyone said this", delivery: .unfiltered)
        let child = TestSupport.result(for: writer, text: "mine", delivery: .selected, parent: raw.id)
        try await pair.publisher.addResult(raw)
        try await pair.publisher.addResult(child)
        _ = try await writer.finish()
        try await pair.publisher.publishPending()
        let shared = try #require(try await pair.recent().first)
        #expect(shared.result?.id == child.id && shared.result?.parentResultID == raw.id)

        let quiet = try await TestSupport.recording(pair.publisher)
        let quietRaw = TestSupport.result(for: quiet, text: "someone else", delivery: .unfiltered)
        try await pair.publisher.addResult(TestSupport.result(for: quiet, text: "", delivery: .selected, parent: quietRaw.id))
        try await pair.publisher.addResult(quietRaw)
        _ = try await quiet.finish()
        try await pair.publisher.publishPending()
        let audioOnly = try #require(try await pair.recent().first { $0.captureID == quiet.id })
        #expect(audioOnly.result == nil && audioOnly.audio != nil)
        let manifest = try String(contentsOf: pair.groupFiles.partition("account-a").appending(path: "manifest.json"), encoding: .utf8)
        #expect(!manifest.contains("everyone said this") && !manifest.contains("someone else"))
    }

    @Test func explicitOffPurgesAndAStaleCachedOnNeverOverridesIt() async throws {
        let pair = try await Pair()
        defer { try? FileManager.default.removeItem(at: pair.directory) }
        let first = try await TestSupport.recording(pair.publisher)
        try await pair.publisher.addResult(TestSupport.result(for: first, text: "before", delivery: .selected))
        try await pair.publisher.publishPending()
        #expect(try await pair.recent().count == 1)

        try await pair.reader.setRecentSharingEnabled(false, session: pair.lease())
        #expect(try await pair.recent().isEmpty)
        let partition = pair.groupFiles.partition("account-a")
        #expect(!FileManager.default.fileExists(atPath: partition.appending(path: "manifest.json").path))
        #expect(!FileManager.default.fileExists(atPath: partition.appending(path: "audio").path))

        let during = try await TestSupport.recording(pair.publisher)
        try await pair.publisher.addResult(TestSupport.result(for: during, text: "while off", delivery: .selected))
        _ = try await during.finish()
        try await pair.publisher.publishPending()
        #expect(!FileManager.default.fileExists(atPath: partition.appending(path: "manifest.json").path))

        await pair.cloud.setProfile(Self.profile(archiveEnabled: false))
        _ = try await pair.publisher.refresh()
        await pair.cloud.setProfile(Self.profile(archiveEnabled: true))
        _ = try await pair.publisher.refresh()
        _ = try await pair.reader.refresh()
        let after = try await TestSupport.recording(pair.publisher)
        try await pair.publisher.addResult(TestSupport.result(for: after, text: "after", delivery: .selected))
        try await pair.publisher.publishPending()
        #expect(try await pair.recent().map(\.captureID) == [after.id])
    }

    @Test func remoteOffBlocksTheOtherAppsCachedConsentThroughReenable() async throws {
        let pair = try await Pair()
        defer { try? FileManager.default.removeItem(at: pair.directory) }
        await pair.cloud.setProfile(Self.profile(archiveEnabled: false))
        _ = try await pair.reader.refresh()
        let writer = try await TestSupport.recording(pair.publisher)
        try await pair.publisher.addResult(TestSupport.result(for: writer, text: "private", delivery: .selected))
        _ = try await writer.finish()
        try await pair.publisher.publishPending()
        #expect(try RecentGroup.manifest(in: pair.groupFiles.partition("account-a")).items.isEmpty)
        await pair.cloud.setProfile(Self.profile(archiveEnabled: true))
        _ = try await pair.reader.refresh()
        try await pair.publisher.publishPending()
        #expect(try await pair.recent().isEmpty)
    }

    @Test func oversizedTextNeverEvictsThePreviousSnapshot() throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let group = try #require(RecentGroup(.publisher(groupIdentifier: "group.test", environment: "Development"), container: directory))
        func item(_ text: String) -> RecentItem {
            RecentItem(captureID: UUID(), startedAt: .now, source: "test",
                result: .init(id: UUID(), createdAt: .now, text: text, model: "test", parentResultID: nil), audio: nil)
        }
        let first = item("retained")
        _ = try group.prepare(first, account: "account-a", now: .now)
        let error = #expect(throws: DictationLibraryError.self) {
            _ = try group.prepare(item(String(repeating: "x", count: 1 << 20)), account: "account-a", now: .now)
        }
        guard case .capacityExceeded = error else {
            Issue.record("Expected the manifest size limit")
            return
        }
        #expect(try RecentGroup.manifest(in: group.partition("account-a")).items.map(\.captureID) == [first.captureID])
    }

    @Test func explicitOnAfterOffSharesOnlyLaterDictations() async throws {
        let pair = try await Pair()
        defer { try? FileManager.default.removeItem(at: pair.directory) }
        try await pair.reader.setRecentSharingEnabled(false, session: pair.lease())
        let during = try await TestSupport.recording(pair.publisher)
        try await pair.publisher.addResult(TestSupport.result(for: during, text: "while off", delivery: .selected))
        try await pair.reader.setRecentSharingEnabled(true, session: pair.lease())
        try await pair.publisher.publishPending()
        #expect(try await pair.recent().isEmpty)
        let later = try await TestSupport.recording(pair.publisher)
        try await pair.publisher.addResult(TestSupport.result(for: later, text: "later", delivery: .selected))
        try await pair.publisher.publishPending()
        #expect(try await pair.recent().map(\.captureID) == [later.id])
    }

    @Test func accountChangesFenceReadsAndPurgeTheDepartedAccount() async throws {
        let pair = try await Pair()
        defer { try? FileManager.default.removeItem(at: pair.directory) }
        let writer = try await TestSupport.recording(pair.publisher)
        try await pair.publisher.addResult(TestSupport.result(for: writer, text: "account a", delivery: .selected))
        try await pair.publisher.publishPending()
        let leaseA = try await pair.lease()
        #expect(try await pair.reader.recentDictations(session: leaseA).count == 1)

        await pair.reader.accountStatusDidChange()
        #expect(await pair.reader.confirmedSession() == nil)
        await #expect(throws: DictationLibraryError.accountChanged) { try await pair.reader.recentDictations(session: leaseA) }
        await #expect(throws: DictationLibraryError.accountChanged) { try await pair.reader.copyRecentOriginal(for: writer.id, to: pair.directory.appending(path: "x.caf"), session: leaseA) }

        await pair.cloud.setAccount("account-b")
        _ = try? await pair.reader.refresh()
        _ = try await pair.reader.refresh()
        let leaseB = try await pair.lease()
        #expect(leaseB.accountIdentifier == "account-b")
        #expect(try await pair.reader.recentDictations(session: leaseB).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: pair.groupFiles.partition("account-a").path))
    }

    @Test func coldReadersWaitForIdentityButNotForTheRemoteProfile() async throws {
        let pair = try await Pair()
        defer { try? FileManager.default.removeItem(at: pair.directory) }
        let writer = try await TestSupport.recording(pair.publisher)
        try await pair.publisher.addResult(TestSupport.result(for: writer, text: "cold", delivery: .selected))
        try await pair.publisher.publishPending()
        let earlier = try await pair.lease()

        let cold = try pair.reopenedReader()
        #expect(await cold.confirmedSession() == nil)
        await #expect(throws: DictationLibraryError.accountChanged) { try await cold.recentDictations(session: earlier) }
        await pair.cloud.holdNextProfileRead()
        let refresh = Task { try await cold.refresh() }
        await pair.cloud.waitUntilProfileReadHeld()
        let lease = try #require(await cold.confirmedSession())
        #expect(try await cold.recentDictations(session: lease).map(\.captureID) == [writer.id])
        await pair.cloud.releaseProfileRead()
        _ = try await refresh.value
    }

    @Test(.timeLimit(.minutes(1))) func darwinNotificationsWakeAnActiveReader() async throws {
        let pair = try await Pair()
        defer { try? FileManager.default.removeItem(at: pair.directory) }
        var events = await pair.reader.recentEvents().makeAsyncIterator()
        try #require(await events.next() != nil)
        let writer = try await TestSupport.recording(pair.publisher)
        try await pair.publisher.addResult(TestSupport.result(for: writer, text: "ping", delivery: .selected))
        try await pair.publisher.publishPending()
        #expect(await events.next() != nil)
    }

    @Test func unavailableGroupsLeaveTheOrdinaryStoreWorking() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try DictationLibraryStore(directory: directory, source: "test", capacityBytes: 256 * 1_024 * 1_024, cloud: cloud, chunkBytes: 16 * 1_024,
            recent: .publisher(groupIdentifier: "", environment: "Production"))
        _ = try await store.refresh()
        let lease = try #require(await store.confirmedSession())
        let writer = try await TestSupport.recording(store, seconds: 0.2)
        try await store.addResult(TestSupport.result(for: writer, text: "still works", delivery: .selected))
        _ = try await writer.finish()
        #expect(try await store.publishPending().pendingCaptureCount == 0)
        await #expect(throws: DictationLibraryError.recentSharingUnavailable) { try await store.recentDictations(session: lease) }
        await #expect(throws: DictationLibraryError.recentSharingUnavailable) { try await store.setRecentSharingEnabled(false, session: lease) }
    }

    @Test func oldestAudioIsEvictedFirstAndRetiredItemsAreNotRepublished() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let group = try #require(RecentGroup(.publisher(groupIdentifier: "group.test", environment: "Development"), container: directory.appending(path: "group")))
        let now = Date.now
        let size: Int64 = 25 * 1_024 * 1_024
        let source = directory.appending(path: "original.caf")
        FileManager.default.createFile(atPath: source.path, contents: nil)
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
        let audio = RecentItem.Audio(byteCount: size, sha256: try LibraryFiles.hashFile(source))
        let items = (0..<3).map { RecentItem(captureID: UUID(), startedAt: now.addingTimeInterval(Double($0 - 3) * 60), source: "remotecoder", result: nil, audio: audio) }
        for item in items {
            guard case .committed(_, let reservation?) = try group.prepare(item, account: "account-a", now: now) else { Issue.record("no reservation"); return }
            let staging = group.stagingURL(reservation, account: "account-a")
            try await RecentGroup.stage(source, to: staging, audio: audio)
            #expect(try group.install(reservation, staged: staging, account: "account-a"))
        }
        let partition = group.partition("account-a")
        let manifest = try RecentGroup.manifest(in: partition)
        #expect(manifest.items.map(\.captureID) == items.reversed().map(\.captureID))
        #expect(manifest.items.map { $0.audio != nil } == [true, true, false])
        #expect(!FileManager.default.fileExists(atPath: partition.appending(path: "audio/\(items[0].captureID.uuidString).caf").path))
        guard case .committed(false, nil) = try group.prepare(items[0], account: "account-a", now: now) else { Issue.record("evicted audio was republished"); return }

        for index in 0..<RecentGroup.itemLimit {
            let text = RecentItem(captureID: UUID(), startedAt: now.addingTimeInterval(Double(index)), source: "remotecoder",
                result: .init(id: UUID(), createdAt: now.addingTimeInterval(Double(index)), text: "\(index)", model: "model-a", parentResultID: nil), audio: nil)
            _ = try group.prepare(text, account: "account-a", now: now)
        }
        let limited = try RecentGroup.manifest(in: partition)
        #expect(limited.items.count == RecentGroup.itemLimit)
        #expect(!limited.items.contains { $0.captureID == items[2].captureID })
        #expect(try FileManager.default.contentsOfDirectory(atPath: partition.appending(path: "audio").path).isEmpty)
        _ = try group.prepare(items[2], account: "account-a", now: now)
        #expect(try !RecentGroup.manifest(in: partition).items.contains { $0.captureID == items[2].captureID })
    }

    @Test func cleanupWithoutAWriterExpiresItemsAndAbandonedStaging() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let group = try #require(RecentGroup(.reader(groupIdentifier: "group.test", environment: "Development"), container: directory.appending(path: "group")))
        let source = directory.appending(path: "original.caf")
        try Data("audio bytes".utf8).write(to: source)
        let audio = RecentItem.Audio(byteCount: 11, sha256: try LibraryFiles.hashFile(source))
        let now = Date(timeIntervalSinceReferenceDate: 819_000_000.0.nextUp.nextUp.nextUp)
        let storedNow = try LibraryFiles.decode([Date].self, from: LibraryFiles.encode([now]))[0]
        try #require(storedNow > now)
        let item = RecentItem(captureID: UUID(), startedAt: now, source: "remotecoder",
            result: .init(id: UUID(), createdAt: now, text: "hi", model: "model-a", parentResultID: nil), audio: audio)
        guard case .committed(true, let reservation?) = try group.prepare(item, account: "account-a", now: now) else { Issue.record("no reservation"); return }
        let staging = group.stagingURL(reservation, account: "account-a")
        try await RecentGroup.stage(source, to: staging, audio: audio)

        _ = try group.maintain(account: "account-a", now: now)
        #expect(FileManager.default.fileExists(atPath: staging.path))
        #expect(try group.maintain(account: "account-a", now: now.addingTimeInterval(RecentGroup.staleReservation + 1)))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(try !group.install(reservation, staged: staging, account: "account-a"))
        let partition = group.partition("account-a")
        let retained = try #require(try RecentGroup.manifest(in: partition).items.first)
        #expect(retained.captureID == item.captureID)
        #expect(retained.result?.text == "hi")
        #expect(retained.audio == nil)

        guard case .committed(_, let second?) = try group.prepare(item, account: "account-a", now: now) else { Issue.record("no reservation"); return }
        let secondStaging = group.stagingURL(second, account: "account-a")
        try await RecentGroup.stage(source, to: secondStaging, audio: audio)
        try group.purge(account: "account-a", explicitOff: false, now: now)
        #expect(try !group.install(second, staged: secondStaging, account: "account-a"))
        #expect(!FileManager.default.fileExists(atPath: secondStaging.path))

        _ = try group.enable(account: "account-a", now: now)
        let fresh = RecentItem(captureID: UUID(), startedAt: now.addingTimeInterval(1), source: "remotecoder", result: item.result, audio: nil)
        _ = try group.prepare(fresh, account: "account-a", now: now.addingTimeInterval(1))
        #expect(try group.maintain(account: "account-a", now: now.addingTimeInterval(RecentGroup.retention + 2)))
        #expect(try RecentGroup.manifest(in: partition).items.isEmpty)
    }

    @Test func readersRejectSubstitutedOriginals() async throws {
        let pair = try await Pair()
        defer { try? FileManager.default.removeItem(at: pair.directory) }
        let writer = try await TestSupport.recording(pair.publisher, seconds: 0.3)
        try await pair.publisher.addResult(TestSupport.result(for: writer, text: "audio", delivery: .selected))
        let capture = try await writer.finish()
        try await pair.publisher.publishPending()
        let installed = pair.groupFiles.partition("account-a").appending(path: "audio/\(capture.id.uuidString).caf")
        let decoy = pair.directory.appending(path: "decoy.caf")
        try Data(contentsOf: installed).write(to: decoy)
        try FileManager.default.removeItem(at: installed)
        try FileManager.default.createSymbolicLink(at: installed, withDestinationURL: decoy)
        let destination = pair.directory.appending(path: "copy.caf")
        await #expect(throws: DictationLibraryError.invalidRecord(installed.lastPathComponent)) { try await pair.reader.copyRecentOriginal(for: capture.id, to: destination, session: pair.lease()) }
        try FileManager.default.removeItem(at: installed)
        try Data("short".utf8).write(to: installed)
        await #expect(throws: DictationLibraryError.contentConflict(capture.id.uuidString)) { try await pair.reader.copyRecentOriginal(for: capture.id, to: destination, session: pair.lease()) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }
}
