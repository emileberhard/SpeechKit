import Foundation
import Testing
@testable import SpeechKit

@Suite(.timeLimit(.minutes(1)))
struct RealtimeTranscriptionSessionTests {
    @Test func progressiveEmptyRecordingFailsTheEventStream() async throws {
        let session = ProgressiveRealtimeTranscriptionSession(provider: UnansweredProgressiveProvider(), request: .init())
        let events = try await session.connectTranscription()
        try await session.requestCommit()

        let error = try await #require(throws: SpeechKitError.self) {
            for try await _ in events {}
        }
        guard case .invalidRequest = error else {
            Issue.record("Expected empty audio to be rejected, got \(error)")
            return
        }
        await session.disconnect()
    }

    @Test func progressiveDisconnectEndsAPendingFinalizationWithoutAnError() async throws {
        let session = ProgressiveRealtimeTranscriptionSession(provider: UnansweredProgressiveProvider(), request: .init())
        let events = try await session.connectTranscription()
        try await session.sendAudioChunk(Data([0, 0]))
        try await session.requestCommit()
        await #expect(throws: ProgressiveTranscriptionError.alreadyFinished) { try await session.requestCommit() }

        await session.disconnect()
        await session.disconnect()

        var received: [RealtimeTranscriptionEvent] = []
        for try await event in events {
            received.append(event)
        }
        #expect(received.isEmpty)
        await #expect(throws: CancellationError.self) { try await session.sendAudioChunk(Data([0, 0])) }
    }

    @Test func progressiveSessionConnectsOnlyOnce() async throws {
        let session = ProgressiveRealtimeTranscriptionSession(provider: UnansweredProgressiveProvider(), request: .init())
        _ = try await session.connectTranscription()

        await #expect(throws: ProgressiveTranscriptionError.alreadyFinished) { try await session.connectTranscription() }
        await session.disconnect()
        await #expect(throws: CancellationError.self) { try await session.connectTranscription() }
    }

    @Test func transcriptJoinsSpokenCommitsAndSkipsSoundEvents() {
        var transcript = RealtimeTranscript()
        #expect(transcript.text == nil)

        let accepted = [" hello ", "   ", "[laughter] [music]", "world. [applause]"].map { transcript.append($0) }

        #expect(accepted == [true, false, false, true])
        #expect(transcript.text == "hello world. [applause]")
    }
}

private struct UnansweredProgressiveProvider: ProgressiveTranscriptionProvider {
    let id = "unanswered"
    let progressiveSampleRate = 16_000
    let maximumAudioByteCount = 1_000_000

    func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        throw SpeechKitError.invalidRequest("Batch transcription is outside this test")
    }

    func startProgressiveTranscription(
        _ request: ProgressiveTranscriptionRequest
    ) async throws -> ProgressiveTranscriptionSession {
        try .unansweredTestSession()
    }
}
