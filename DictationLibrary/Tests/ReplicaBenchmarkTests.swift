import Foundation
import Synchronization
import Testing
@testable import DictationLibrary

@Suite(.enabled(if: ProcessInfo.processInfo.environment["SPEECHKIT_BENCHMARK"] == "1"), .serialized)
struct ReplicaBenchmarkTests {
    private static let captureCount = 11_000
    private static let resultCount = 11_000

    @Test func emptyDeltaRefreshAtReplicaScale() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = FakeCloud(profile: TestSupport.profile)
        let session = try #require(await TestSupport.verifiedStore(directory.appending(path: "producer"), cloud: cloud).accountSession())
        let root = directory.appending(path: "archive")
        try Self.writeReplica(in: LibraryFiles(root: root).partition("account-a"))

        let clock = ContinuousClock()
        let archive = try TestSupport.archive(root, cloud: cloud, capacity: 64 * 1_024 * 1_024 * 1_024)
        let rebuild = try await clock.measure { try await archive.refresh() }
        var full: DictationCatalogChanges?
        let fullRead = try await clock.measure { full = try await archive.changes(since: nil) }
        var cursor = try #require(full).cursor
        #expect(full?.entries.count == Self.captureCount)
        #expect(full?.entries.reduce(0) { $0 + $1.results.count } == Self.resultCount)

        var warm: [Duration] = []
        for _ in 0..<20 {
            warm.append(try await clock.measure {
                try await archive.refresh()
                try await archive.publishPendingResults(session: session)
                let delta = try await archive.changes(since: cursor)
                #expect(delta.entries.isEmpty && !delta.isComplete)
                cursor = delta.cursor
            })
        }

        let reopened = try TestSupport.archive(root, cloud: cloud, capacity: 64 * 1_024 * 1_024 * 1_024)
        let reopen = try await clock.measure {
            try await reopened.refresh()
            #expect(try await reopened.changes(since: cursor).entries.isEmpty)
        }

        let median = warm.sorted()[warm.count / 2]
        print("replica-scale captures=\(Self.captureCount) results=\(Self.resultCount) rebuild+refresh=\(rebuild) fullRead=\(fullRead) reopen+emptyDelta=\(reopen) warmEmptyDelta median=\(median) max=\(warm.max()!)")
        #expect(median < .milliseconds(100))
    }

    private static func writeReplica(in partition: URL) throws {
        let plan = DictationPlan(unverifiedProfile: TestSupport.profile, context: .prose, capabilities: try TestSupport.capabilities())
        let text = String(repeating: "Synthetic dictation text for scale measurement. ", count: 12)
        let original = Data(count: 1_024)
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        let failures = Mutex<[any Error]>([])
        DispatchQueue.concurrentPerform(iterations: captureCount) { index in
            do {
                let id = UUID()
                let folder = partition.appending(path: "captures/\(id.uuidString)", directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: folder.appending(path: "results"), withIntermediateDirectories: true)
                let startedAt = start.addingTimeInterval(Double(index) * 60)
                let capture = DictationCapture(formatVersion: 1, id: id, account: nil, source: "benchmark", startedAt: startedAt, sampleRate: 48_000, plan: plan,
                    finishedAt: startedAt.addingTimeInterval(20), interrupted: false, originalSHA256: String(repeating: "0", count: 64), originalByteCount: Int64(original.count))
                try LibraryFiles.encode(capture).write(to: folder.appending(path: "capture.json"))
                try original.write(to: folder.appending(path: "original.caf"))
                guard index < resultCount else { return }
                let result = DictationResultVersion(id: UUID(), captureID: id, createdAt: startedAt.addingTimeInterval(21), kind: .providerOutput, text: text,
                    model: "model-a", contextWasUsed: false, parentResultID: nil, plan: plan)
                try LibraryFiles.encode(result).write(to: folder.appending(path: "results/\(result.id.uuidString).json"))
            } catch {
                failures.withLock { $0.append(error) }
            }
        }
        if let failure = failures.withLock({ $0.first }) { throw failure }
    }
}
