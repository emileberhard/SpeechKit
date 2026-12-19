import Foundation
import Testing
@testable import DictationLibrary

@Suite struct DetachedCaptureTests {
    private static func plan() throws -> DictationPlan {
        DictationPlan(unverifiedProfile: TestSupport.profile, context: .prose, capabilities: try TestSupport.capabilities())
    }

    private static func write(id: UUID, expectedAccount: String?, into inbox: URL, sealing: Bool = true) async throws -> URL {
        let folder = inbox.appending(path: id.uuidString, directoryHint: .isDirectory)
        let writer = try DictationCaptureWriter.detached(id: id, plan: try plan(), source: "keyboard", expectedAccount: expectedAccount,
                                                        folder: folder, capacityBytes: 64 * 1_024 * 1_024)
        let audio = TestSupport.buffer(seconds: 2)
        try writer.configure(format: audio.format)
        writer.append(audio)
        if sealing { _ = try await writer.finish() }
        return folder
    }

    @Test func aDetachedCaptureKeepsItsIDAndIsAssignedToTheExpectedAccountOnAdoption() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let folder = try await Self.write(id: id, expectedAccount: "account-a", into: directory.appending(path: "inbox"))
        let store = try await TestSupport.verifiedStore(directory.appending(path: "library"), cloud: FakeCloud(profile: TestSupport.profile))

        let adopted = try await store.adopt(folder: folder)

        #expect(adopted.id == id)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(try await store.ownership(ofCapture: id) == .current)
        let entry = try #require(try await store.entry(for: id))
        #expect(entry.capture.source == "keyboard")
        #expect(entry.originalURL != nil)
    }

    @Test func adoptingTheSameCaptureTwiceKeepsOneCopy() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let inbox = directory.appending(path: "inbox")
        let folder = try await Self.write(id: id, expectedAccount: "account-a", into: inbox)
        let copy = directory.appending(path: "copy/\(id.uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder, to: copy)
        let store = try await TestSupport.verifiedStore(directory.appending(path: "library"), cloud: FakeCloud(profile: TestSupport.profile))

        _ = try await store.adopt(folder: folder)
        _ = try await store.adopt(folder: copy)

        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(try await store.entries().map(\.id) == [id])
    }

    @Test func anUnsealedCaptureFromAKilledWriterIsSealedOnAdoption() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let folder = try await Self.write(id: id, expectedAccount: "account-a", into: directory.appending(path: "inbox"), sealing: false)
        let store = try await TestSupport.verifiedStore(directory.appending(path: "library"), cloud: FakeCloud(profile: TestSupport.profile))

        _ = try await store.adopt(folder: folder)

        let entry = try #require(try await store.entry(for: id))
        #expect(entry.capture.interrupted)
        #expect(entry.capture.originalSHA256 != nil)
    }

    @Test func anUnsealedCaptureCanBeSealedWithoutAStore() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = try await Self.write(id: UUID(), expectedAccount: nil, into: directory.appending(path: "inbox"), sealing: false)

        let original = try DictationCaptureWriter.sealedOriginal(in: folder)

        #expect(original == folder.appending(path: "original.caf"))
        #expect(try original.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 > 0)
        #expect(try DictationCaptureWriter.sealedOriginal(in: folder) == original)
    }

    @Test func aCaptureExpectingAnotherAccountStaysOutOfThisAccount() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let id = UUID()
        let folder = try await Self.write(id: id, expectedAccount: "account-b", into: directory.appending(path: "inbox"))
        let store = try await TestSupport.verifiedStore(directory.appending(path: "library"), cloud: FakeCloud(profile: TestSupport.profile))

        _ = try await store.adopt(folder: folder)

        #expect(try await store.ownership(ofCapture: id) == .held)
        #expect(try await store.entries().isEmpty)
    }
}
