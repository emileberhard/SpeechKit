import Foundation
import Testing
@testable import SpeechKit

struct GeminiRealtimeTests {
    @Test func buildsAuthenticatedWebSocketRequest() throws {
        let session = GeminiRealtimeSession(configuration: .init(access: try .testRouter()))

        let request = try session.webSocketRequest()

        #expect(request.url?.absoluteString
            == "wss://router.test/vendors/google/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent")
        #expect(request.allHTTPHeaderFields == ["Authorization": "Bearer llmr_test"])
    }

    @Test func buildsSmartManualVADSetup() throws {
        let object = try jsonObject(GeminiRealtimeAPI.Setup(configuration: .init(
            access: .testRouter(),
            customVocabulary: [" SpeechKit ", "Stockholm", ""],
            languageHints: ["sv", "en"],
            mode: .smart
        )))
        let setup = try #require(object["setup"] as? [String: Any])
        let generation = try #require(setup["generationConfig"] as? [String: Any])
        let realtime = try #require(setup["realtimeInputConfig"] as? [String: Any])
        let automaticVAD = try #require(realtime["automaticActivityDetection"] as? [String: Any])
        let transcription = try #require(setup["inputAudioTranscription"] as? [String: Any])

        #expect(setup["model"] as? String == "models/gemini-3.5-transcribe-live")
        #expect(generation["responseModalities"] as? [String] == ["TEXT"])
        #expect(automaticVAD["disabled"] as? Bool == true)
        #expect(transcription["languageCodes"] as? [String] == ["sv-SE", "en-US"])
        #expect(transcription["customVocabulary"] as? [String] == ["SpeechKit", "Stockholm"])
        #expect(transcription["mode"] as? String == "SMART")
    }

    @Test func buildsAudioAndActivityMessages() throws {
        let start = try jsonObject(GeminiRealtimeAPI.InputPayload(realtimeInput: .activityStart))
        let end = try jsonObject(GeminiRealtimeAPI.InputPayload(realtimeInput: .activityEnd))
        let audio = try jsonObject(GeminiRealtimeAPI.InputPayload(
            realtimeInput: .audio(data: Data([0x01, 0x02]), mimeType: "audio/pcm;rate=16000")
        ))

        #expect(start as NSDictionary == ["realtimeInput": ["activityStart": [String: String]()]])
        #expect(end as NSDictionary == ["realtimeInput": ["activityEnd": [String: String]()]])
        #expect(audio as NSDictionary == ["realtimeInput": ["audio": ["data": "AQI=", "mimeType": "audio/pcm;rate=16000"]]])
    }

    @Test func finalizesOnTheTranscriptOfTheEndedActivity() throws {
        var decoder = GeminiRealtimeDecoder()
        #expect(try decoder.decode(json: #"{"setupComplete":{}}"#) == [.ready])
        #expect(try decoder.decode(json: #"{"serverContent":{"interimInputTranscription":{"text":"Hej"}}}"#).isEmpty)
        #expect(try decoder.decode(json: #"{"serverContent":{"inputTranscription":{"text":"Hej Stockholm."}}}"#)
            == .finalized("Hej Stockholm."))
    }

    @Test func surfacesServerErrors() {
        var decoder = GeminiRealtimeDecoder()
        #expect(throws: RealtimeSessionError.server(message: "Gemini realtime error: RESOURCE_EXHAUSTED: Rate limited: 429")) {
            try decoder.decode(json: #"{"error":{"code":429,"message":"Rate limited","status":"RESOURCE_EXHAUSTED"}}"#)
        }
    }
}
