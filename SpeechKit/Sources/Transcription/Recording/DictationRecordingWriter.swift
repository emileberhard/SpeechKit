import Foundation
import Synchronization

public final class DictationRecordingWriter<Owner: Codable & Sendable>: Sendable {
    private struct State: Sendable {
        var closed = false
        var failure: (any Error)?
        var flushing: Task<Void, Never>?
        var audioByteCount = 0
        var unsyncedByteCount = 0
    }

    public var id: UUID { manifest.id }

    private let manifest: DictationRecordingManifest<Owner>
    private let folder: URL
    private let handle: FileHandle
    private let state = Mutex(State())

    package static func start(
        manifest: DictationRecordingManifest<Owner>,
        in storeDirectory: URL
    ) throws -> DictationRecordingWriter<Owner> {
        let encodedManifest = try DictationRecordingFormat.encode(manifest)
        let folder = DictationRecordingFormat.folder(for: manifest.id, in: storeDirectory.resolvingSymlinksInPath())
        OpenDictationRecordings.insert(folder)
        let descriptor: Int32
        do {
            try RecordingFileSystem.createProtectedDirectory(folder)
            try RecordingFileSystem.syncDirectory(storeDirectory)
            try RecordingFileSystem.replaceFile(
                folder.appending(path: DictationRecordingFormat.manifestFileName),
                with: encodedManifest
            )
            descriptor = try RecordingFileSystem.createAppendOnlyFile(
                folder.appending(path: DictationRecordingFormat.audioFileName)
            )
            do {
                try RecordingFileSystem.syncDirectory(folder)
            } catch {
                Darwin.close(descriptor)
                throw error
            }
        } catch {
            try? FileManager.default.removeItem(at: folder)
            OpenDictationRecordings.remove(folder)
            throw error
        }
        return DictationRecordingWriter(manifest: manifest, folder: folder, descriptor: descriptor)
    }

    private init(manifest: DictationRecordingManifest<Owner>, folder: URL, descriptor: Int32) {
        self.manifest = manifest
        self.folder = folder
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    deinit {
        if !state.withLock({ $0.closed }) { OpenDictationRecordings.remove(folder) }
    }

    public func append(_ pcm16: Data) {
        let bytesPerSecond = manifest.sampleRate * MemoryLayout<Int16>.size
        let failure = state.withLock { state -> (any Error)? in
            guard !state.closed, state.failure == nil else { return nil }
            do {
                guard pcm16.count.isMultiple(of: MemoryLayout<Int16>.size) else {
                    throw SpeechKitError.invalidRequest("PCM16 chunks must contain complete samples")
                }
                try RecordingFileSystem.write(pcm16, to: handle.fileDescriptor)
                state.audioByteCount += pcm16.count
                state.unsyncedByteCount += pcm16.count
                if state.unsyncedByteCount >= bytesPerSecond, state.flushing == nil {
                    state.unsyncedByteCount = 0
                    state.flushing = Task.detached { [weak self, handle] in
                        repeat {
                            do {
                                try RecordingFileSystem.sync(handle.fileDescriptor)
                            } catch {
                                self?.flushingFailed(error)
                                return
                            }
                        } while self?.requiresAnotherSync(bytesPerSecond) == true
                    }
                }
                return nil
            } catch {
                state.failure = error
                return error
            }
        }
        if let failure {
            RecordingFileSystem.logWriteFailure(failure, id: manifest.id)
        }
    }

    private func requiresAnotherSync(_ threshold: Int) -> Bool {
        state.withLock { state in
            guard !state.closed, state.failure == nil, state.unsyncedByteCount >= threshold else {
                state.flushing = nil
                return false
            }
            state.unsyncedByteCount = 0
            return true
        }
    }

    private func flushingFailed(_ error: any Error) {
        let first = state.withLock { state in
            state.flushing = nil
            guard state.failure == nil else { return false }
            state.failure = error
            return true
        }
        if first { RecordingFileSystem.logWriteFailure(error, id: manifest.id) }
    }

    private func stopAppending() async throws {
        let pending = try state.withLock { state in
            guard !state.closed else { throw DictationRecordingError.alreadyFinished }
            state.closed = true
            return state.flushing
        }
        await pending?.value
    }

    @concurrent public func finish() async throws -> DictationRecording<Owner> {
        try await stopAppending()
        defer {
            try? handle.close()
            OpenDictationRecordings.remove(folder)
        }
        let (audioByteCount, failure) = state.withLock { ($0.audioByteCount, $0.failure) }
        try RecordingFileSystem.sync(handle.fileDescriptor)
        let audioURL = folder.appending(path: DictationRecordingFormat.audioFileName)
        if let failure {
            let savedByteCount = try RecordingFileSystem.status(audioURL).map { $0.byteCount - $0.byteCount % MemoryLayout<Int16>.size } ?? 0
            guard savedByteCount > 0 else { throw failure }
            throw IncompleteDictationRecording(
                recording: recording(wasInterrupted: true, audioURL: audioURL, audioByteCount: savedByteCount),
                cause: failure
            )
        }

        var finished = manifest
        finished.finishedAt = Date()
        try RecordingFileSystem.replaceFile(
            folder.appending(path: DictationRecordingFormat.manifestFileName),
            with: DictationRecordingFormat.encode(finished)
        )
        return recording(wasInterrupted: false, audioURL: audioURL, audioByteCount: audioByteCount)
    }

    private func recording(wasInterrupted: Bool, audioURL: URL, audioByteCount: Int) -> DictationRecording<Owner> {
        DictationRecording(
            id: manifest.id,
            owner: manifest.owner,
            startedAt: manifest.startedAt,
            sampleRate: manifest.sampleRate,
            wasInterrupted: wasInterrupted,
            audioURL: audioURL,
            audioByteCount: audioByteCount
        )
    }

    @concurrent public func discard() async throws {
        try await stopAppending()
        try? handle.close()
        defer { OpenDictationRecordings.remove(folder) }
        try RecordingFileSystem.remove(folder)
    }
}
