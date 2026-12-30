import Foundation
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
}
