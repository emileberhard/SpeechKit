import Foundation
import Testing
@testable import SpeechKit

extension ProviderHTTPTests {
    @Test func pinsSingleLanguageWithoutDetection() async throws {
        let json = try await submit(
            configuration: .init(access: routerAccess(), pollInterval: .seconds(1)),
            request: Self.transcriptionRequest(fileExtension: "wav", languageHints: ["sv"], customVocabulary: [])
        )
        #expect(json["speech_models"] as? [String] == ["universal-3-5-pro", "universal-2"])
        #expect(json["language_code"] as? String == "sv")
        #expect(json["language_detection"] == nil)
        #expect(json["language_detection_options"] == nil)
        #expect(json["keyterms_prompt"] == nil)
    }

    @Test func detectsLanguageAmongExpectedLanguages() async throws {
        let json = try await submit(
            configuration: .init(access: routerAccess(), pollInterval: .seconds(1), speechModels: ["universal-3-5-pro"]),
            request: Self.transcriptionRequest(
                fileExtension: "wav", languageHints: ["en", "sv"],
                customVocabulary: [" Stockholm ", "", "one two three four five six seven", "Blåfluff Fantasi"]
            )
        )
        #expect(json["speech_models"] as? [String] == ["universal-3-5-pro"])
        #expect(json["language_code"] == nil)
        #expect(json["language_detection"] as? Bool == true)
        let options = try #require(json["language_detection_options"] as? [String: Any])
        #expect(options["expected_languages"] as? [String] == ["en", "sv"])
        #expect(json["keyterms_prompt"] as? [String] == ["Stockholm", "Blåfluff Fantasi"])
    }

    private func submit(configuration: AssemblyAIProviderConfiguration, request: TranscriptionRequest) async throws -> [String: Any] {
        respond { request, _ in
            let body = switch request.url?.path {
            case "/vendors/assemblyai/v2/upload": #"{"upload_url":"https://files.test/audio"}"#
            case "/vendors/assemblyai/v2/transcript": #"{"id":"abc"}"#
            case "/vendors/assemblyai/v2/transcript/abc": #"{"status":"completed","text":"Done."}"#
            default: throw URLError(.badURL)
            }
            return Self.response(for: request, body: Data(body.utf8))
        }
        let provider = AssemblyAITranscriptionProvider(configuration: configuration)
        _ = try await provider.transcribe(request)
        try #require(requests.count == 3)
        for request in requests {
            #expect(request.url?.host == "router.test")
            Self.expectOnlyRouterCredential(request)
        }
        #expect(requests.map(\.httpMethod) == ["POST", "POST", "GET"])
        let body = try requests[1].bodyData()
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["audio_url"] as? String == "https://files.test/audio")
        return json
    }
}

struct OpenAIRealtimeLanguageHintTests {
    @Test func promptsExpectedLanguagesWhenNoSingleLanguageIsPinned() throws {
        let configuration = try OpenAIRealtimeSessionConfiguration(
            access: .testRouter(),
            modelID: "gpt-4o-mini-transcribe",
            languageHints: ["en", "sv"]
        )

        let payload = OpenAIRealtimeAPI.sessionUpdatePayload(configuration: configuration, languageCode: nil)
        let transcription = payload.session.audio.input.transcription

        #expect(transcription.language == nil)
        #expect(transcription.prompt == "# Expected Languages\nen, sv")
    }

    @Test func pinsASingleLanguageHint() throws {
        let configuration = try OpenAIRealtimeSessionConfiguration(
            access: .testRouter(),
            modelID: "gpt-4o-mini-transcribe",
            languageHints: ["sv"]
        )

        let payload = OpenAIRealtimeAPI.sessionUpdatePayload(configuration: configuration, languageCode: nil)
        let transcription = payload.session.audio.input.transcription

        #expect(transcription.language == "sv")
        #expect(transcription.prompt == nil)
    }

    @Test func connectLanguageOverridesASingleLanguageHint() throws {
        let configuration = try OpenAIRealtimeSessionConfiguration(
            access: .testRouter(),
            modelID: "gpt-4o-mini-transcribe",
            languageHints: ["sv"]
        )

        let payload = OpenAIRealtimeAPI.sessionUpdatePayload(configuration: configuration, languageCode: "en")

        #expect(payload.session.audio.input.transcription.language == "en")
    }

    @Test func omitsLanguagePromptWhenLanguageCodeIsPinned() throws {
        let configuration = try OpenAIRealtimeSessionConfiguration(
            access: .testRouter(),
            modelID: "gpt-4o-mini-transcribe",
            languageHints: ["en", "sv"]
        )

        let payload = OpenAIRealtimeAPI.sessionUpdatePayload(configuration: configuration, languageCode: "sv")
        let transcription = payload.session.audio.input.transcription

        #expect(transcription.language == "sv")
        #expect(transcription.prompt == nil)
    }

    @Test func omitsLanguagePromptForModelsWithoutFreeTextPrompts() throws {
        for modelID in ["whisper-1", "gpt-realtime-whisper"] {
            let configuration = try OpenAIRealtimeSessionConfiguration(
                access: .testRouter(),
                modelID: modelID,
                languageHints: ["en", "sv"]
            )

            let payload = OpenAIRealtimeAPI.sessionUpdatePayload(configuration: configuration, languageCode: nil)

            #expect(payload.session.audio.input.transcription.prompt == nil)
        }
    }
}
