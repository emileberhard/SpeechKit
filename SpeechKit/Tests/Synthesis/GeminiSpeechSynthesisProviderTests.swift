import Foundation
import Testing
@testable import SpeechKit

extension ProviderHTTPTests {
    @Test func generateContentStreamsAudioAndSendsTypedGenerationOptions() async throws {
        respond { request, _ in
            return Self.response(
                for: request,
                headers: ["Content-Type": "text/event-stream"],
                body: Self.generateContentAudioStream([
                    Data([0x01, 0x02]),
                    Data([0x03, 0x04]),
                ])
            )
        }

        let provider = try makeProvider(retryCount: 0)
        let options = try GeminiSpeechSynthesisOptions(
            voice: .kore,
            instructions: "Friendly and conversational."
        )
        let synthesisRequest = SpeechSynthesisRequest(text: "Hello there.", options: options)
        let stream = provider.synthesize(synthesisRequest)

        var chunks: [Data] = []
        for try await chunk in stream {
            #expect(chunk.format == .pcm16Mono24kHz)
            chunks.append(chunk.data)
        }

        #expect(chunks == [Data([1, 2]), Data([3, 4])])
        let request = try #require(requests.first)
        #expect(request.value(forHTTPHeaderField: "Accept") == "text/event-stream")
        #expect(request.value(forHTTPHeaderField: "Api-Revision") == nil)
        #expect(request.url?.absoluteString == "https://router.test/vendors/google/v1beta/models/gemini-3.1-flash-tts-preview:streamGenerateContent?alt=sse")
        Self.expectOnlyRouterCredential(request)

        let bodyData = try request.bodyData()
        let body = try #require(
            JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
        )
        let generation = try #require(body["generationConfig"] as? [String: Any])
        #expect(generation["responseModalities"] as? [String] == ["AUDIO"])
        let speech = try #require(generation["speechConfig"] as? [String: Any])
        let voice = try #require(speech["voiceConfig"] as? [String: Any])
        let prebuilt = try #require(voice["prebuiltVoiceConfig"] as? [String: Any])
        #expect(prebuilt["voiceName"] as? String == "Kore")

        let contents = try #require(body["contents"] as? [[String: Any]])
        let parts = try #require(contents.first?["parts"] as? [[String: Any]])
        let prompt = try #require(parts.first?["text"] as? String)
        #expect(prompt.contains("DIRECTOR'S NOTES:\nFriendly and conversational."))
        #expect(prompt.contains("TRANSCRIPT:\nHello there."))
    }

    @Test func interactionsStreamsAudioAndSendsTypedGenerationOptions() async throws {
        respond { request, _ in
            return Self.response(
                for: request,
                headers: ["Content-Type": "text/event-stream"],
                body: Self.interactionAudioStream([
                    Data([0x01, 0x02]),
                    Data([0x03, 0x04]),
                ])
            )
        }

        let provider = GeminiSpeechSynthesisProvider(configuration: try .init(
            access: routerAccess(), retryCount: 0, transport: .interactions
        ))
        let options = try GeminiSpeechSynthesisOptions(
            voice: .kore,
            instructions: "Friendly and conversational."
        )
        let synthesisRequest = SpeechSynthesisRequest(text: "Hello there.", options: options)

        var chunks: [Data] = []
        for try await chunk in provider.synthesize(synthesisRequest) {
            chunks.append(chunk.data)
        }

        #expect(chunks == [Data([1, 2]), Data([3, 4])])
        let request = try #require(requests.first)
        #expect(request.value(forHTTPHeaderField: "Api-Revision") == "2026-05-20")
        #expect(request.url?.path == "/vendors/google/v1beta/interactions")

        let bodyData = try request.bodyData()
        let body = try #require(
            JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
        )
        #expect(body["model"] as? String == "gemini-3.1-flash-tts-preview")
        #expect(body["stream"] as? Bool == true)
        #expect(body["store"] as? Bool == false)
        #expect((body["input"] as? String)?.contains("Hello there.") == true)
        #expect((body["response_format"] as? [String: Any])?["type"] as? String == "audio")

        let generation = try #require(body["generation_config"] as? [String: Any])
        let voices = try #require(generation["speech_config"] as? [[String: Any]])
        #expect(voices.first?["voice"] as? String == "Kore")
    }

    @Test(arguments: [
        (500, "temporary"),
        (400, #"{"error":{"code":400,"message":"Request contains an invalid argument.","status":"INVALID_ARGUMENT"}}"#),
    ])
    func retriesTransientFailureOnce(status: Int, body: String) async throws {
        respond { request, attempt in
            if attempt == 1 { return Self.response(for: request, statusCode: status, body: Data(body.utf8)) }
            return Self.response(for: request, body: Self.generateContentAudioStream([Data([1, 2])]))
        }
        let provider = try makeProvider(retryCount: 1)
        let request = try SpeechSynthesisRequest(text: "Retry me.", options: GeminiSpeechSynthesisOptions())
        var audio = Data()
        for try await chunk in provider.synthesize(request) { audio.append(chunk.data) }
        #expect(requests.count == 2)
        #expect(audio == Data([1, 2]))
    }

    @Test func doesNotRetrySpecificInvalidArgumentFailure() async throws {
        respond { request, _ in
            let body = """
                {
                  "error": {
                    "code": 400,
                    "message": "Voice name is invalid.",
                    "status": "INVALID_ARGUMENT"
                  }
                }
                """
            return Self.response(for: request, statusCode: 400, body: Data(body.utf8))
        }

        let provider = try makeProvider(retryCount: 1)
        let options = try GeminiSpeechSynthesisOptions()

        do {
            for try await _ in provider.synthesize(
                SpeechSynthesisRequest(text: "Do not retry this.", options: options)
            ) {}
            Issue.record("Expected the specific invalid argument failure")
        } catch SpeechKitError.httpFailure(let statusCode, _) {
            #expect(statusCode == 400)
        }

        #expect(requests.count == 1)
    }

    @Test func rejectsEmptySpeechTextBeforeNetworkRequest() async throws {
        respond { request, _ in
            return Self.response(for: request, statusCode: 200, body: Data())
        }

        let provider = try makeProvider(retryCount: 0)
        let options = try GeminiSpeechSynthesisOptions()

        do {
            for try await _ in provider.synthesize(
                SpeechSynthesisRequest(text: "  \n", options: options)
            ) {}
            Issue.record("Expected empty speech text to fail")
        } catch SpeechKitError.invalidRequest {
            #expect(requests.isEmpty)
        }
    }

    private func makeProvider(retryCount: Int) throws -> GeminiSpeechSynthesisProvider {
        GeminiSpeechSynthesisProvider(configuration: try .init(access: routerAccess(), retryCount: retryCount))
    }

    private static func interactionAudioStream(_ chunks: [Data]) -> Data {
        var events = chunks.map { chunk in
            "event: step.delta\ndata: {\"event_type\":\"step.delta\",\"delta\":{\"type\":\"audio\",\"data\":\"\(chunk.base64EncodedString())\"}}\n"
        }
        events.append("event: done\ndata: [DONE]\n")
        return Data(events.joined(separator: "\n").utf8)
    }

    private static func generateContentAudioStream(_ chunks: [Data]) -> Data {
        let events = chunks.map { chunk in
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"inlineData\":{\"mimeType\":\"audio/l16; rate=24000; channels=1\",\"data\":\"\(chunk.base64EncodedString())\"}}]}}]}\n"
        }
        return Data(events.joined(separator: "\n").utf8)
    }
}
