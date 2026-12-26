import Foundation
import Testing
@testable import SpeechKit

@Suite("Speech playback buffering")
struct SpeechPlaybackBufferingTests {
    @Test func stopCancelsGenerationWhileWaitingForTheFirstChunk() async {
        let player = StreamingSpeechPlayer()
        let stream = SpeechAudioStream(unfolding: {
            await player.stop()
            try Task.checkCancellation()
            return nil
        })
        await #expect(throws: CancellationError.self) { try await player.play(stream) }
    }

    @Test(arguments: [(1.08, false), (0.3, true)])
    func automaticBufferingNeedsSustainableDelivery(delivery: Double, starts: Bool) {
        #expect(SpeechStreamBufferingDecision.shouldStart(
            buffering: .automatic, streamFinished: false, receivedAudioDuration: 0.4,
            queuedAudioDuration: 0.4, deliveryDuration: delivery, underrunCount: 0
        ) == starts)
    }

    @Test(arguments: [(false, 0.4, 0.3), (true, 0.04, 1.0)])
    func completeBufferingWaitsForTheEnd(finished: Bool, audio: Double, delivery: Double) {
        #expect(SpeechStreamBufferingDecision.shouldStart(
            buffering: .complete, streamFinished: finished, receivedAudioDuration: audio,
            queuedAudioDuration: audio, deliveryDuration: delivery, underrunCount: 0
        ) == finished)
    }

    @Test(arguments: [(0.8, false), (1.0, true)])
    func explicitStreamingHonorsMinimumBuffer(queued: Double, starts: Bool) {
        #expect(SpeechStreamBufferingDecision.shouldStart(
            buffering: .streaming(minimumBufferedDuration: .seconds(1)), streamFinished: false,
            receivedAudioDuration: 1, queuedAudioDuration: queued, deliveryDuration: 0.3, underrunCount: 0
        ) == starts)
    }

    @Test("Voice chat keeps its audio session active")
    func voiceChatPlaybackConfiguration() {
        guard case .managed(
            usage: .voiceChat,
            output: .builtInSpeakerWhenAvailable,
            deactivatesAfterPlayback: false
        ) = SpeechPlaybackConfiguration.voiceChat.audioSession else {
            Issue.record("Expected the voice-chat audio session preset")
            return
        }
    }
}
