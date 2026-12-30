import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import SpeechKit

@Suite(.timeLimit(.minutes(1)))
struct SpeechRelayTests {
    @Test func rejectsRelayURLsAndTokensThatCannotBeSentSafely() {
        for url in [
            "ftp://gateway.test/speech/openai",
            "https://user:secret@gateway.test/speech/openai",
            "https://gateway.test/speech/openai?key=value",
            "https://gateway.test/speech/openai#fragment",
        ] {
            #expect(throws: SpeechKitError.self) {
                try SpeechRelay(baseURL: URL(string: url)!, bearerToken: "rc1.token")
            }
        }
        for token in ["", "two words", "line\nbreak"] {
            #expect(throws: SpeechKitError.self) {
                try SpeechRelay(baseURL: URL(string: "https://gateway.test/speech/openai")!, bearerToken: token)
            }
        }
    }

    @Test func realtimeSessionsConnectThroughTheRelayWithoutProviderCredentials() async throws {
        let openAI = try await OpenAIRealtimeSession(
            configuration: .init(access: Self.relay("openai"))
        ).makeWebSocketRequest()
        let elevenLabs = try ElevenLabsRealtimeSession(
            configuration: .init(access: Self.relay("elevenlabs"), languageHints: ["sv"])
        ).webSocketRequest()
        let gemini = try await GeminiRealtimeSession(
            configuration: .init(access: Self.relay("gemini"))
        ).makeWebSocketRequest()
        let assemblyAI = try AssemblyAIRealtimeSession(
            configuration: .init(access: Self.relay("assemblyai"))
        ).webSocketRequest()

        #expect(openAI.url?.absoluteString == "wss://gateway.test:8787/speech/openai/v1/realtime?intent=transcription")
        #expect(
            gemini.url?.absoluteString
                == "wss://gateway.test:8787/speech/gemini/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        )
        #expect(elevenLabs.url?.path == "/speech/elevenlabs/v1/speech-to-text/realtime")
        #expect(Self.queryValue("language_code", in: elevenLabs) == "sv")
        #expect(Self.queryValue("model_id", in: elevenLabs) == "scribe_v2_realtime")
        #expect(assemblyAI.url?.path == "/speech/assemblyai/v3/ws")
        #expect(Self.queryValue("speech_model", in: assemblyAI) == "universal-3-5-pro")

        for request in [openAI, elevenLabs, gemini, assemblyAI] {
            #expect(request.url?.scheme == "wss")
            #expect(request.url?.host == "gateway.test")
            #expect(request.url?.port == 8787)
            #expect(Self.queryValue("key", in: request) == nil)
            #expect(request.allHTTPHeaderFields == ["Authorization": "Bearer rc1.installation"])
        }
    }

    @Test func plainHTTPRelayUsesPlainWebSocketAndIgnoresTrailingSlash() async throws {
        let access = SpeechProviderAccess.relay(
            try SpeechRelay(baseURL: URL(string: "http://gateway.internal.test:8787/speech/openai/")!, bearerToken: "rc1.token")
        )
        let request = try await OpenAIRealtimeSession(configuration: .init(access: access)).makeWebSocketRequest()

        #expect(request.url?.absoluteString == "ws://gateway.internal.test:8787/speech/openai/v1/realtime?intent=transcription")
    }

    private static func speechRelay(_ provider: String) throws -> SpeechRelay {
        try SpeechRelay(
            baseURL: URL(string: "https://gateway.test:8787/speech/\(provider)")!,
            bearerToken: "rc1.installation"
        )
    }

    private static func relay(_ provider: String) throws -> SpeechProviderAccess {
        .relay(try speechRelay(provider))
    }

    private static func queryValue(_ name: String, in request: URLRequest) -> String? {
        request.url
            .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .queryItems?
            .first { $0.name == name }?
            .value
    }
}
