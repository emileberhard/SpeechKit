import Foundation
import Synchronization
import Testing
@testable import SpeechKit

@Suite(.timeLimit(.minutes(1)))
struct ProviderRoundTripTests {
    @Test func aBatchTranscriptionReachesTheRelayAndReturnsItsText() async throws {
        let server = try TestServer { connection in
            let request = connection.readRequest()
            let isComplete = request.hasPrefix("POST /speech/azure/speechtotext/transcriptions:transcribe?api-version=")
                && request.contains("Authorization: Bearer rc1.installation") && request.contains("name=\"audio\"")
            let body = isComplete ? #"{"combinedPhrases":[{"text":"Hej på dig."}]}"# : "{}"
            connection.write(Data(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)".utf8
            ))
        }
        defer { server.stop() }
        let relay = try SpeechRelay(baseURL: URL(string: "http://127.0.0.1:\(server.port)/speech/azure")!, bearerToken: "rc1.installation")
        let provider = AzureSpeechTranscriptionProvider(configuration: try .init(access: .relay(relay)))
        let audio = try TranscriptionAudio(
            data: PCM16WAVFile.data(pcmData: Data(count: 3_200), sampleRate: 16_000),
            fileName: "sound.wav", mimeType: "audio/wav", fileExtension: "wav"
        )
        #expect(try await provider.transcribe(TranscriptionRequest(audio: audio, languageHints: [], customVocabulary: [])).text == "Hej på dig.")
    }

    @Test func aTimedTranscriptComesBackFromARouterThatWasBusy() async throws {
        let attempts = Mutex(0)
        let server = try TestServer { connection in
            _ = connection.readRequest()
            let attempt = attempts.withLock { $0 += 1; return $0 }
            let body = #"{"text":"Hej du.","words":[{"text":"Hej du.","start":0.5,"end":1,"type":"word","speaker_id":"a"}]}"#
            connection.write(Data((attempt == 1
                ? "HTTP/1.1 503 Busy\r\nRetry-After: 0\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                : "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)").utf8))
        }
        defer { server.stop() }
        let router = try LLMRouter(origin: URL(string: "http://127.0.0.1:\(server.port)")!, key: "llmr_test")
        let audio = try TranscriptionAudio(data: Data(count: 100), fileName: "sound.wav", mimeType: "audio/wav", fileExtension: "wav")
        let transcript = try await ElevenLabsTranscriptionProvider(configuration: .init(access: .router(router)))
            .transcribeTimed(TranscriptionRequest(audio: audio, languageHints: [], customVocabulary: []))
        #expect(transcript.turns.map(\.range) == [.milliseconds(500)..<Duration.seconds(1)])
        #expect(attempts.withLock { $0 } == 2)
    }
}
