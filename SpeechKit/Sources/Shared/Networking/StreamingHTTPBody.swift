import Foundation
import Synchronization

/// A bounded producer queue feeding a native bound stream. Foundation stream
/// operations and callbacks stay on one dedicated run loop, never an audio
/// callback or Swift's cooperative executor.
final class StreamingHTTPBody: NSObject, StreamDelegate, @unchecked Sendable {
    private enum Phase { case accepting, finishing, cancelled }
    private struct State {
        var chunks: [Data] = []
        var bufferedBytes = 0
        var phase = Phase.accepting
        var hasStarted = false
        var runLoop: CFRunLoop?
    }

    private let state = Mutex(State())
    private let capacity: Int
    private let output: OutputStream
    private let onFailure: @Sendable (any Error) -> Void
    private let onClose: @Sendable () -> Void

    // Accessed only by the stream's worker thread.
    private var pending = Data()
    private var pendingOffset = 0
    private var isClosed = false

    init(
        output: OutputStream,
        capacity: Int,
        onFailure: @escaping @Sendable (any Error) -> Void,
        onClose: @escaping @Sendable () -> Void
    ) {
        self.output = output
        self.capacity = capacity
        self.onFailure = onFailure
        self.onClose = onClose
    }

    func append(_ data: Data) throws {
        try enqueue(data, then: .accepting)
    }

    func finish(suffix: Data) throws {
        try enqueue(suffix, then: .finishing)
    }

    private func enqueue(_ data: Data, then phase: Phase) throws {
        let runLoop = try state.withLock { state -> CFRunLoop? in
            guard state.phase != .cancelled else { throw CancellationError() }
            guard state.phase == .accepting else { throw ProgressiveTranscriptionError.alreadyFinished }
            guard data.count <= capacity - state.bufferedBytes else {
                throw ProgressiveTranscriptionError.bufferOverflow
            }
            if !data.isEmpty {
                state.chunks.append(data)
                state.bufferedBytes += data.count
            }
            state.phase = phase
            return state.runLoop
        }
        wake(runLoop)
    }

    func cancel() {
        let runLoop = state.withLock { state in
            state.phase = .cancelled
            state.chunks.removeAll()
            return state.runLoop
        }
        wake(runLoop)
    }

    func start() {
        let shouldStart = state.withLock { state in
            guard !state.hasStarted else { return false }
            state.hasStarted = true
            return true
        }
        guard shouldStart else { return }
        let thread = Thread { [self] in run() }
        thread.name = "SpeechKit streamed upload"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func wake(_ runLoop: CFRunLoop?) {
        guard let runLoop else { return }
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { [self] in drain() }
        CFRunLoopWakeUp(runLoop)
    }

    private func run() {
        output.delegate = self
        output.schedule(in: .current, forMode: .default)
        output.open()
        state.withLock { $0.runLoop = CFRunLoopGetCurrent() }
        drain()
        if !isClosed { CFRunLoopRun() }
        output.remove(from: .current, forMode: .default)
        output.delegate = nil
        state.withLock {
            $0.runLoop = nil
            $0.chunks.removeAll()
            $0.bufferedBytes = 0
        }
    }

    func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        switch eventCode {
        case .openCompleted, .hasSpaceAvailable:
            drain()
        case .errorOccurred, .endEncountered:
            guard !isClosed else { return }
            close()
            onFailure(ProgressiveTranscriptionError.bodyStreamFailed)
        default:
            break
        }
    }

    private func drain() {
        guard !isClosed else { return }
        while true {
            let phase = state.withLock { state in
                if state.phase != .cancelled, pendingOffset == pending.count {
                    pending = state.chunks.isEmpty ? Data() : state.chunks.removeFirst()
                    pendingOffset = 0
                }
                return state.phase
            }
            switch phase {
            case .cancelled:
                close()
                return
            case .finishing where pending.isEmpty:
                onClose()
                close()
                return
            case .accepting, .finishing:
                break
            }
            guard pendingOffset < pending.count, output.hasSpaceAvailable else { return }
            let written = pending.withUnsafeBytes { bytes in
                output.write(
                    bytes.bindMemory(to: UInt8.self).baseAddress! + pendingOffset,
                    maxLength: min(4_096, pending.count - pendingOffset)
                )
            }
            guard written > 0 else {
                close()
                onFailure(ProgressiveTranscriptionError.bodyStreamFailed)
                return
            }
            pendingOffset += written
            state.withLock { $0.bufferedBytes -= written }
        }
    }

    private func close() {
        isClosed = true
        state.withLock { $0.runLoop = nil }
        output.close()
        pending = Data()
        CFRunLoopStop(CFRunLoopGetCurrent())
    }
}
