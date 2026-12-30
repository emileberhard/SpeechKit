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

extension RealtimeTranscriptionSession {
    public var finalizationTimeout: Duration { .seconds(5) }
}
