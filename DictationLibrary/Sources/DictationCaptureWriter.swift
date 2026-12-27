import AudioToolbox
import AVFAudio
import Foundation
import SpeechKit
import Synchronization

public struct IncompleteLibraryCapture: Error, Sendable {
    public let capture: DictationCapture
    public let cause: any Error
}

final class LibraryCapacity: Sendable {
    private struct Usage {
        var measured: Int64?
        var delta: Int64 = 0
        var total: Int64 { (measured ?? 0) + delta }
    }

    private let usage: Mutex<Usage>
    let limit: Int64

    init(limit: Int64) {
        self.limit = limit
        usage = Mutex(Usage(measured: nil))
    }

    var usedBytes: Int64 { usage.withLock { $0.total } }
    var isMeasured: Bool { usage.withLock { $0.measured != nil } }

    func measured(_ bytes: Int64) {
        usage.withLock { if $0.measured == nil { $0.measured = bytes } }
    }

    func reserve(_ count: Int64) throws {
        try usage.withLock { usage in
            guard count >= 0, count <= limit - usage.total else { throw DictationLibraryError.capacityExceeded(limit: limit, used: usage.total) }
            usage.delta += count
        }
    }

    func requireHeadroom(_ count: Int64) throws {
        try usage.withLock { usage in
            guard count <= limit - usage.total else { throw DictationLibraryError.capacityExceeded(limit: limit, used: usage.total) }
        }
    }

    func release(_ count: Int64) { usage.withLock { $0.delta -= count } }

    func grow(_ count: Int64) { usage.withLock { $0.delta += count } }

    @discardableResult func write<T: Encodable>(_ value: T, to url: URL) throws -> Int64 {
        try write(LibraryFiles.encode(value), to: url)
    }

    @discardableResult func write(_ bytes: Data, to url: URL) throws -> Int64 {
        try write(bytes, to: url, reserving: reserve)
    }

    @discardableResult func writeBeyondLimit<T: Encodable>(_ value: T, to url: URL) throws -> Int64 {
        try writeBeyondLimit(LibraryFiles.encode(value), to: url)
    }

    @discardableResult func writeBeyondLimit(_ bytes: Data, to url: URL) throws -> Int64 {
        try write(bytes, to: url, reserving: grow)
    }

    private func write(_ bytes: Data, to url: URL, reserving reserve: (Int64) throws -> Void) throws -> Int64 {
        try RecordingFileSystem.createProtectedDirectory(url.deletingLastPathComponent())
        let previous = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let increase = Int64(bytes.count) - previous
        if increase > 0 { try reserve(increase) }
        do { try RecordingFileSystem.replaceFile(url, with: bytes) }
        catch {
            if increase > 0 { release(increase) }
            throw error
        }
        if increase < 0 { release(-increase) }
        return increase
    }

    @discardableResult func remove(_ url: URL) throws -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
        let bytes = values?.isDirectory == true ? try LibraryFiles(root: url).usedBytes() : Int64(values?.fileSize ?? 0)
        try RecordingFileSystem.remove(url)
        release(bytes)
        return bytes
    }
}

public final class DictationCaptureWriter: Sendable {
    private enum Phase { case recording, finishing, finished }

    private struct State {
        var capture: DictationCapture
        var journal: DictationRecordingWriter<DictationCapture>?
        var converter: AVAudioConverter?
        var format: AVAudioFormat?
        var byteCount: Int64 = 0
        var journalMetadataBytes: Int64 = 0
        var failure: (any Error)?
        var ownership: FileHandle?
        var phase = Phase.recording
    }

    public let id: UUID
    public let plan: DictationPlan
    public let originalURL: URL
    private let folder: URL
    private let capacity: LibraryCapacity
    private let state: Mutex<State>
    private let sealed: @Sendable (UUID) -> Void

    init(capture: DictationCapture, folder: URL, capacity: LibraryCapacity, ownership: FileHandle?, sealed: @escaping @Sendable (UUID) -> Void) throws {
        id = capture.id
        plan = capture.plan
        originalURL = folder.appending(path: "original.caf")
        self.folder = folder
        self.capacity = capacity
        self.sealed = sealed
        state = Mutex(State(capture: capture, ownership: ownership))
        try capacity.write(capture, to: folder.appending(path: "capture.json"))
    }

    public static func detached(id: UUID, plan: DictationPlan, source: String, expectedAccount: String?, folder: URL, capacityBytes: Int64) throws -> DictationCaptureWriter {
        guard capacityBytes > 0, !source.isEmpty else { throw DictationLibraryError.invalidConfiguration }
        let capture = DictationCapture(formatVersion: 1, id: id, account: nil, source: source, startedAt: .now, sampleRate: nil, plan: plan, finishedAt: nil,
                                       interrupted: false, originalSHA256: nil, originalByteCount: nil, expectedAccount: expectedAccount)
        return try DictationCaptureWriter(capture: capture, folder: folder, capacity: LibraryCapacity(limit: capacityBytes), ownership: nil) { _ in }
    }

    public static func sealedOriginal(in folder: URL) throws -> URL {
        let original = folder.appending(path: "original.caf")
        guard !FileManager.default.fileExists(atPath: original.path) else { return original }
        let capture = try LibraryFiles.read(DictationCapture.self, at: folder.appending(path: "capture.json"))
        guard let rate = capture.sampleRate else { throw DictationLibraryError.noAudio }
        try OpusOriginal.seal(pcm: folder.appending(path: "journal/\(capture.id.uuidString)/audio.pcm"), sampleRate: rate,
                              destination: original, capacity: LibraryCapacity(limit: .max))
        return original
    }

    public func configure(format: AVAudioFormat) throws {
        try state.withLock { state in
            guard state.phase == .recording, state.journal == nil else { throw DictationLibraryError.recordingFinished }
            guard format.sampleRate > 0, format.sampleRate <= 192_000,
                  let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: format.sampleRate, channels: 1, interleaved: true),
                  let converter = AVAudioConverter(from: format, to: output) else { throw DictationLibraryError.invalidConfiguration }
            state.capture.sampleRate = Int(format.sampleRate)
            try capacity.write(state.capture, to: folder.appending(path: "capture.json"))
            let manifest = DictationRecordingManifest(formatVersion: 1, id: id, startedAt: state.capture.startedAt, sampleRate: Int(format.sampleRate), owner: state.capture, finishedAt: nil)
            let journalDirectory = folder.appending(path: "journal")
            try RecordingFileSystem.createProtectedDirectory(journalDirectory)
            let metadataBytes = Int64(try LibraryFiles.encode(manifest).count) + 64
            try capacity.reserve(metadataBytes)
            do { state.journal = try DictationRecordingWriter.start(manifest: manifest, in: journalDirectory) }
            catch { capacity.release(metadataBytes); throw error }
            state.journalMetadataBytes = metadataBytes
            state.format = format
            state.converter = converter
        }
    }

    public func append(_ buffer: AVAudioPCMBuffer) {
        guard buffer.frameLength > 0 else { return }
        state.withLock { state in
            guard state.phase == .recording, state.failure == nil else { return }
            do {
                guard state.format == buffer.format, let converter = state.converter, let journal = state.journal,
                      let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: buffer.frameLength) else {
                    throw DictationLibraryError.invalidConfiguration
                }
                try converter.convert(to: output, from: buffer)
                guard let samples = output.int16ChannelData?[0] else { throw DictationLibraryError.invalidConfiguration }
                let count = Int(output.frameLength) * MemoryLayout<Int16>.size
                try capacity.reserve(Int64(count))
                journal.append(Data(bytes: samples, count: count))
                state.byteCount += Int64(count)
            } catch { state.failure = error }
        }
    }

    var isFinished: Bool { state.withLock { $0.phase == .finished } }

    @concurrent public func finish() async throws -> DictationCapture {
        var (capture, journal, count, metadataBytes, failure) = try state.withLock { state in
            guard state.phase == .recording else { throw DictationLibraryError.recordingFinished }
            state.phase = .finishing
            return (state.capture, state.journal, state.byteCount, state.journalMetadataBytes, state.failure)
        }
        defer {
            state.withLock {
                $0.phase = .finished
                $0.ownership = nil
            }
        }
        guard let journal, count > 0, let rate = capture.sampleRate else {
            if let journal { try await journal.discard(); capacity.release(metadataBytes) }
            throw failure ?? DictationLibraryError.noAudio
        }
        do { _ = try await journal.finish() }
        catch let incomplete as IncompleteDictationRecording<DictationCapture> { failure = incomplete.cause }
        catch { failure = error }
        let actualMetadataBytes = Int64(try folder.appending(path: "journal/\(id.uuidString)/recording.json").resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        if metadataBytes > actualMetadataBytes { capacity.release(metadataBytes - actualMetadataBytes) }
        metadataBytes = actualMetadataBytes
        let pcm = folder.appending(path: "journal/\(id.uuidString)/audio.pcm")
        capture.interrupted = failure != nil
        capture.finishedAt = .now
        do {
            let original = originalURL
            try OpusOriginal.seal(pcm: pcm, sampleRate: rate, destination: original, capacity: capacity)
            capture.originalSHA256 = try LibraryFiles.hashFile(original)
            capture.originalByteCount = Int64(try original.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            try capacity.write(capture, to: folder.appending(path: "capture.json"))
            try RecordingFileSystem.remove(folder.appending(path: "journal"))
            capacity.release(count + metadataBytes)
            sealed(id)
        } catch {
            capture.interrupted = true
            try capacity.write(capture, to: folder.appending(path: "capture.json"))
            throw IncompleteLibraryCapture(capture: capture, cause: error)
        }
        if let failure { throw IncompleteLibraryCapture(capture: capture, cause: failure) }
        return capture
    }
}

enum OpusOriginal {
    static func seal(pcm: URL, sampleRate: Int, destination: URL, capacity: LibraryCapacity) throws {
        let byteCount = Int64(try pcm.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        guard byteCount >= 2 else { throw DictationLibraryError.noAudio }
        let temporary = destination.appendingPathExtension("sealing")
        let output = try Output(url: temporary, capacity: capacity)
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            try encode(pcm: pcm, sampleRate: sampleRate, output: output)
        } catch {
            throw output.failure ?? error
        }
        if let failure = output.failure { throw failure }
        try output.handle.synchronize()
        try output.handle.close()
        try FileManager.default.moveItem(at: temporary, to: destination)
        output.commit()
        try RecordingFileSystem.syncDirectory(destination.deletingLastPathComponent())
    }

    private final class Output {
        let handle: FileHandle
        let capacity: LibraryCapacity
        var size: Int64 = 0
        var failure: (any Error)?
        private var reserved: Int64 = 0

        init(url: URL, capacity: LibraryCapacity) throws {
            self.capacity = capacity
            let fd = open(url.path, O_RDWR | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        deinit { capacity.release(reserved) }

        func commit() { reserved -= size }

        static func from(_ pointer: UnsafeMutableRawPointer) -> Output {
            Unmanaged<Output>.fromOpaque(pointer).takeUnretainedValue()
        }

        func resize(to end: Int64, write: () throws -> Void) -> OSStatus {
            guard failure == nil else { return kAudioFileUnspecifiedError }
            do {
                if end > reserved {
                    try capacity.reserve(end - reserved)
                    reserved = end
                }
                try write()
                size = end
                return noErr
            } catch {
                failure = error
                return kAudioFileUnspecifiedError
            }
        }
    }

    private static func encode(pcm: URL, sampleRate: Int, output: Output) throws {
        var format = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: 960, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        var initialized: AudioFileID?
        try check(AudioFileInitializeWithCallbacks(Unmanaged.passUnretained(output).toOpaque(), { pointer, position, count, bytes, actual in
            let file = Output.from(pointer)
            let read = pread(file.handle.fileDescriptor, bytes, Int(count), position)
            guard read >= 0 else { return kAudioFileUnspecifiedError }
            actual.pointee = UInt32(read)
            return noErr
        }, { pointer, position, count, bytes, actual in
            let file = Output.from(pointer)
            actual.pointee = 0
            return file.resize(to: max(file.size, position + Int64(count))) {
                try file.handle.seek(toOffset: UInt64(position))
                try file.handle.write(contentsOf: UnsafeRawBufferPointer(start: bytes, count: Int(count)))
                actual.pointee = count
            }
        }, { Output.from($0).size }, { pointer, size in
            let file = Output.from(pointer)
            return file.resize(to: size) { try file.handle.truncate(atOffset: UInt64(size)) }
        }, kAudioFileCAFType, &format, [], &initialized))
        guard let audioFile = initialized else { throw DictationLibraryError.invalidConfiguration }
        var closed = false
        defer { if !closed { AudioFileClose(audioFile) } }
        var created: ExtAudioFileRef?
        try check(ExtAudioFileWrapAudioFileID(audioFile, true, &created))
        guard let file = created else { throw DictationLibraryError.invalidConfiguration }
        var disposed = false
        defer { if !disposed { ExtAudioFileDispose(file) } }
        var zero: Float64 = 0
        try check(AudioFileSetProperty(audioFile, kAudioFilePropertyReserveDuration, UInt32(MemoryLayout<Float64>.size), &zero))
        guard let client = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate), channels: 1, interleaved: true) else { throw DictationLibraryError.invalidConfiguration }
        var clientDescription = client.streamDescription.pointee
        try check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat, UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &clientDescription))
        var converter: AudioConverterRef?
        var size = UInt32(MemoryLayout<AudioConverterRef?>.size)
        try check(ExtAudioFileGetProperty(file, kExtAudioFileProperty_AudioConverter, &size, &converter))
        guard let converter else { throw DictationLibraryError.invalidConfiguration }
        var bitRate: UInt32 = 96_000
        try check(AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitRate))
        let input = try FileHandle(forReadingFrom: pcm)
        defer { try? input.close() }
        while let bytes = try input.read(upToCount: 32_768), bytes.count >= 2 {
            try bytes.withUnsafeBytes { raw in
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes.count - bytes.count % 2), mData: UnsafeMutableRawPointer(mutating: raw.baseAddress)))
                try check(ExtAudioFileWrite(file, UInt32(bytes.count / 2), &list))
            }
        }
        let status = ExtAudioFileDispose(file)
        disposed = true
        try check(status)
        let closeStatus = AudioFileClose(audioFile)
        closed = true
        try check(closeStatus)
    }

    private static func check(_ status: OSStatus) throws {
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
