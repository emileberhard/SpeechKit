import Foundation

public enum RealtimeTranscriptionEvent: Sendable, Equatable {
    case committedTranscript(String)
    case finalizationCompleted
}

public protocol RealtimeTranscriptionSession: Sendable {
    var sampleRate: Int { get }
    var finalizationTimeout: Duration { get }
    func connectTranscription() async throws -> AsyncThrowingStream<RealtimeTranscriptionEvent, Error>
    func sendAudioChunk(_ audioData: Data) async throws
    func requestCommit() async throws
    func disconnect() async
}

func distinctBaseLanguageCodes(from hints: [String]) -> [String] {
    var seen: Set<String> = []
    return hints.compactMap { hint in
        let trimmed = hint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let code = (Locale.Language(identifier: trimmed).languageCode?.identifier ?? trimmed).lowercased()
        return seen.insert(code).inserted ? code : nil
    }
}

extension AsyncThrowingStream where Element: Sendable, Failure == Error {
    func realtimeTranscriptionEvents(
        _ transform: @escaping @Sendable (Element) -> [RealtimeTranscriptionEvent]
    ) -> AsyncThrowingStream<RealtimeTranscriptionEvent, Error> {
        realtimeTranscriptionEvents(tracking: ()) { _, event in transform(event) }
    }

    func realtimeTranscriptionEvents<State: Sendable>(
        tracking initialState: State,
        _ transform: @escaping @Sendable (inout State, Element) throws -> [RealtimeTranscriptionEvent]
    ) -> AsyncThrowingStream<RealtimeTranscriptionEvent, Error> {
        AsyncThrowingStream<RealtimeTranscriptionEvent, Error> { continuation in
            let relay = Task {
                var state = initialState
                do {
                    for try await event in self {
                        for transcriptionEvent in try transform(&state, event) {
                            continuation.yield(transcriptionEvent)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in relay.cancel() }
        }
    }
}

public actor ProgressiveRealtimeTranscriptionSession: RealtimeTranscriptionSession {
    public nonisolated let sampleRate: Int
    private let provider: any ProgressiveTranscriptionProvider
    private let request: ProgressiveTranscriptionRequest
    private var state = State.idle

    private enum State {
        case idle
        case claimed
        case connected(
            ProgressiveTranscriptionSession,
            AsyncThrowingStream<RealtimeTranscriptionEvent, Error>.Continuation,
            finish: Task<Void, Never>?
        )
        case disconnected(uploadedBytes: Int64?)
    }

    public init(provider: any ProgressiveTranscriptionProvider, request: ProgressiveTranscriptionRequest) {
        self.provider = provider
        self.request = request
        self.sampleRate = provider.progressiveSampleRate
    }

    public var uploadedBodyByteCount: Int64? {
        get async {
            switch state {
            case .idle, .claimed: nil
            case .connected(let upload, _, _): upload.uploadedBodyByteCount
            case .disconnected(let bytes): bytes
            }
        }
    }

    public nonisolated var finalizationTimeout: Duration { .seconds(8) }

    public func connectTranscription() async throws -> AsyncThrowingStream<RealtimeTranscriptionEvent, Error> {
        if case .disconnected = state { throw CancellationError() }
        guard case .idle = state else { throw ProgressiveTranscriptionError.alreadyFinished }
        state = .claimed
        let session = try await provider.startProgressiveTranscription(request)
        guard case .claimed = state, !Task.isCancelled else {
            await session.cancel()
            throw CancellationError()
        }
        let events = AsyncThrowingStream<RealtimeTranscriptionEvent, Error>.makeStream(
            bufferingPolicy: .bufferingOldest(2)
        )
        state = .connected(session, events.continuation, finish: nil)
        return events.stream
    }

    public func sendAudioChunk(_ audioData: Data) async throws {
        guard case .connected(let upload, let events, _) = state else { throw CancellationError() }
        do {
            try await upload.appendAudio(audioData)
        } catch {
            events.finish(throwing: error)
            throw error
        }
    }

    public func requestCommit() throws {
        guard case .connected(let upload, let events, let finish) = state else { throw CancellationError() }
        guard finish == nil else { throw ProgressiveTranscriptionError.alreadyFinished }
        let task = Task { [weak self] in
            let result = await Result { try await upload.finish() }
            await self?.complete(result)
        }
        state = .connected(upload, events, finish: task)
    }

    public func disconnect() async {
        switch state {
        case .idle, .claimed:
            state = .disconnected(uploadedBytes: nil)
        case .connected(let upload, let events, let finish):
            state = .disconnected(uploadedBytes: upload.uploadedBodyByteCount)
            events.finish()
            finish?.cancel()
            await upload.cancel()
        case .disconnected:
            return
        }
    }

    private func complete(_ result: Result<TranscriptionResult, Error>) {
        guard case .connected(_, let events, _) = state else { return }
        switch result {
        case .success(let transcript):
            events.yield(.committedTranscript(transcript.text))
            events.yield(.finalizationCompleted)
        case .failure(let error):
            events.finish(throwing: error)
        }
    }
}
