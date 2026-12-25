import Foundation
import Synchronization

public final class RealtimeDictation: Sendable {
    public let sampleRate: Int
    private let input: RealtimeDictationInput
    private let transcription: Task<String, any Error>

    public init(session: any RealtimeTranscriptionSession) {
        let run = RealtimeDictationRun(session: session)
        sampleRate = session.sampleRate
        input = run.input
        transcription = Task { try await run.transcribe() }
    }

    deinit {
        transcription.cancel()
    }

    public func append(_ pcm16: Data) {
        input.append(pcm16)
    }

    public func endInput() {
        input.finish()
    }

    public func finish() async throws -> String {
        endInput()
        return try await withTaskCancellationHandler {
            try await transcription.value
        } onCancel: { [transcription] in
            transcription.cancel()
        }
    }

    public func cancel() async {
        transcription.cancel()
        _ = await transcription.result
    }
}

public enum RealtimeDictationError: Error, Sendable {
    case connectionFailed(any Error)
    case streamFailed(any Error)
    case commitFailed(any Error)
    case streamEnded
    case finalizationTimedOut
    case audioBufferOverflow
}

extension RealtimeDictationError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let error):
            "Realtime transcription could not connect: \(error.localizedDescription)"
        case .streamFailed(let error):
            "Realtime transcription failed: \(error.localizedDescription)"
        case .commitFailed(let error):
            "Realtime transcription could not request the final transcript: \(error.localizedDescription)"
        case .streamEnded:
            "Realtime transcription ended before the final transcript"
        case .finalizationTimedOut:
            "Realtime transcription did not deliver the final transcript in time"
        case .audioBufferOverflow:
            "Realtime transcription fell too far behind the recording"
        }
    }
}

enum RealtimeDictationSignal: Sendable {
    case event(RealtimeTranscriptionEvent)
    case finishRequested(audioByteCount: Int, unprocessedByteCount: Int)
    case audioDelivered
}

final class RealtimeDictationInput: Sendable {
    static let maximumPendingSeconds = 60

    private enum Phase { case recording, finished, stopped }

    private struct State {
        var phase = Phase.recording
        var appendedByteCount = 0
        var dequeuedByteCount = 0
        var firstDequeueAt: ContinuousClock.Instant?

        var pendingByteCount: Int { appendedByteCount - dequeuedByteCount }
    }

    let audio: AsyncStream<Data>
    private let audioContinuation: AsyncStream<Data>.Continuation
    private let signal: AsyncThrowingStream<RealtimeDictationSignal, Error>.Continuation
    private let bytesPerSecond: Int
    private let maximumPendingByteCount: Int
    private let state = Mutex(State())

    init(
        bytesPerSecond: Int,
        maximumPendingByteCount: Int,
        signal: AsyncThrowingStream<RealtimeDictationSignal, Error>.Continuation
    ) {
        (audio, audioContinuation) = AsyncStream<Data>.makeStream()
        self.bytesPerSecond = bytesPerSecond
        self.maximumPendingByteCount = maximumPendingByteCount
        self.signal = signal
    }

    var pendingByteCount: Int {
        state.withLock { $0.pendingByteCount }
    }

    var hasFinished: Bool {
        state.withLock { $0.phase == .finished }
    }

    func append(_ pcm16: Data) {
        guard !pcm16.isEmpty else { return }
        let rejection = state.withLock { state -> (any Error)? in
            guard state.phase == .recording else { return nil }
            guard pcm16.count.isMultiple(of: MemoryLayout<Int16>.size) else {
                state.phase = .stopped
                return SpeechKitError.invalidRequest("PCM16 chunks must contain complete samples")
            }
            guard pcm16.count <= maximumPendingByteCount - state.pendingByteCount else {
                state.phase = .stopped
                return RealtimeDictationError.audioBufferOverflow
            }
            state.appendedByteCount += pcm16.count
            audioContinuation.yield(pcm16)
            return nil
        }
        if let rejection {
            audioContinuation.finish()
            signal.finish(throwing: rejection)
        }
    }

    func finish() {
        let now = ContinuousClock.now
        let request = state.withLock { state -> RealtimeDictationSignal? in
            guard state.phase == .recording else { return nil }
            state.phase = .finished
            let realTimeByteCount = state.firstDequeueAt.map { Self.byteCount(of: now - $0, bytesPerSecond: bytesPerSecond) } ?? 0
            return .finishRequested(
                audioByteCount: state.appendedByteCount,
                unprocessedByteCount: state.pendingByteCount + max(0, state.dequeuedByteCount - realTimeByteCount)
            )
        }
        guard let request else { return }
        signal.yield(request)
        audioContinuation.finish()
    }

    func didDequeue(_ byteCount: Int) {
        let now = ContinuousClock.now
        state.withLock { state in
            state.dequeuedByteCount += byteCount
            if state.firstDequeueAt == nil { state.firstDequeueAt = now }
        }
    }

    private static func byteCount(of duration: Duration, bytesPerSecond: Int) -> Int {
        Int(duration.attoseconds * Int128(bytesPerSecond) / 1_000_000_000_000_000_000)
    }

    func stop() {
        state.withLock { state in
            if state.phase == .recording { state.phase = .stopped }
        }
        audioContinuation.finish()
    }
}

private final class RealtimeDictationRun: Sendable {
    private enum Connection { case active, failed, tornDown }

    let input: RealtimeDictationInput
    private let session: any RealtimeTranscriptionSession
    private let signals: AsyncThrowingStream<RealtimeDictationSignal, Error>
    private let signal: AsyncThrowingStream<RealtimeDictationSignal, Error>.Continuation
    private let connection = Mutex(Connection.active)

    init(session: any RealtimeTranscriptionSession) {
        self.session = session
        (signals, signal) = AsyncThrowingStream.makeStream()
        let bytesPerSecond = session.sampleRate * MemoryLayout<Int16>.size
        input = RealtimeDictationInput(
            bytesPerSecond: bytesPerSecond,
            maximumPendingByteCount: RealtimeDictationInput.maximumPendingSeconds * bytesPerSecond,
            signal: signal
        )
    }

    func transcribe() async throws -> String {
        let streaming = Task { await connectAndStream() }
        return try await withThrowingTaskGroup(of: Void.self) { group in
            defer {
                group.cancelAll()
                streaming.cancel()
                await tearDown()
            }
            do {
                return try await follow(group: &group)
            } catch {
                try Task.checkCancellation()
                throw error
            }
        }
    }

    private func follow(group: inout ThrowingTaskGroup<Void, Error>) async throws -> String {
        var transcript = RealtimeTranscript()
        var awaitingFinalization = false
        for try await received in signals {
            switch received {
            case .event(.committedTranscript(let text)):
                transcript.append(text)
            case .event(.finalizationCompleted):
                if awaitingFinalization { return transcript.text ?? "" }
            case .finishRequested(let audioByteCount, let unprocessedByteCount):
                guard audioByteCount > 0 else { return "" }
                let unprocessedAudio = Duration.seconds(unprocessedByteCount / MemoryLayout<Int16>.size) / session.sampleRate
                let timeout = session.finalizationTimeout + unprocessedAudio
                group.addTask { [signal] in
                    guard (try? await Task.sleep(for: timeout)) != nil else { return }
                    signal.finish(throwing: RealtimeDictationError.finalizationTimedOut)
                }
            case .audioDelivered:
                awaitingFinalization = true
                group.addTask { [session, signal] in
                    do {
                        try await session.requestCommit()
                    } catch {
                        signal.finish(throwing: RealtimeDictationError.commitFailed(error))
                    }
                }
            }
        }
        throw CancellationError()
    }

    private func connectAndStream() async {
        let events: AsyncThrowingStream<RealtimeTranscriptionEvent, Error>
        do {
            try Task.checkCancellation()
            events = try await session.connectTranscription()
        } catch {
            connection.withLock { connection in
                if connection == .active { connection = .failed }
            }
            signal.finish(throwing: RealtimeDictationError.connectionFailed(error))
            return
        }
        guard connection.withLock({ $0 == .active }) else {
            await session.disconnect()
            return
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.forward(events) }
            group.addTask { await self.sendAudio() }
        }
    }

    private func forward(_ events: AsyncThrowingStream<RealtimeTranscriptionEvent, Error>) async {
        do {
            for try await event in events {
                signal.yield(.event(event))
            }
            signal.finish(throwing: RealtimeDictationError.streamEnded)
        } catch {
            signal.finish(throwing: RealtimeDictationError.streamFailed(error))
        }
    }

    private func sendAudio() async {
        for await chunk in input.audio {
            input.didDequeue(chunk.count)
            do {
                try await session.sendAudioChunk(chunk)
            } catch {
                signal.finish(throwing: RealtimeDictationError.streamFailed(error))
                return
            }
        }
        guard !Task.isCancelled, input.hasFinished else { return }
        signal.yield(.audioDelivered)
    }

    private func tearDown() async {
        input.stop()
        signal.finish()
        let mayHoldConnection = connection.withLock { connection in
            defer { connection = .tornDown }
            return connection != .failed
        }
        if mayHoldConnection {
            await session.disconnect()
        }
    }
}
