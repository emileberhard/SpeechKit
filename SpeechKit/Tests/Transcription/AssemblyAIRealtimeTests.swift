import Foundation
import Testing
@testable import SpeechKit

struct AssemblyAIRealtimeTests {
    @Test func buildsCurrentStreamingRequest() throws {
        let session = AssemblyAIRealtimeSession(configuration: try .init(
            access: .testRouter(),
            keyterms: [" SpeechKit ", "Stockholm", ""],
            languageHints: [" sv-SE ", "en", "sv", " "]
        ))

        let request = try session.webSocketRequest()

        #expect(request.url?.scheme == "wss")
        #expect(request.url?.host == "router.test")
        #expect(request.url?.path == "/vendors/assemblyai-streaming/v3/ws")
        #expect(request.queryItems == [
            .init(name: "sample_rate", value: "16000"),
            .init(name: "speech_model", value: "universal-3-5-pro"),
            .init(name: "mode", value: "balanced"),
            .init(name: "language_codes", value: #"["sv","en"]"#),
            .init(name: "keyterms_prompt", value: #"["SpeechKit","Stockholm"]"#),
        ])
        #expect(request.allHTTPHeaderFields == ["Authorization": "Bearer llmr_test"])
    }

    @Test func validatesAndFiltersRealtimeKeyterms() throws {
        let access = try SpeechProviderAccess.testRouter()
        for keyterms in [Array(repeating: "term", count: 101), [String(repeating: "x", count: 51)]] {
            #expect(throws: SpeechKitError.self) {
                try AssemblyAIRealtimeSessionConfiguration(access: access, keyterms: keyterms)
            }
        }

        let compatible = AssemblyAIRealtimeSessionConfiguration.compatibleKeyterms(
            from: [" SpeechKit ", "", String(repeating: "x", count: 51), "Stockholm"]
        )
        #expect(compatible == ["SpeechKit", "Stockholm"])
    }

    @Test func buildsForceEndpointAndTerminateMessages() throws {
        #expect(try jsonObject(AssemblyAIRealtimeCommand.forceEndpoint) as? [String: String] == ["type": "ForceEndpoint"])
        #expect(try jsonObject(AssemblyAIRealtimeCommand.terminate) as? [String: String] == ["type": "Terminate"])
    }

    @Test func finalizesOnlyOnTerminationAndKeepsEveryTurnBeforeIt() throws {
        var decoder = AssemblyAIRealtimeDecoder()
        let events = try [
            #"{"type":"Begin","id":"session-1","expires_at":123,"configuration":{"model":"universal-3-5-pro"}}"#,
            #"{"type":"SpeechStarted","timestamp":10}"#,
            #"{"type":"Turn","turn_order":0,"end_of_turn":true,"turn_is_formatted":true,"transcript":"ended before the stop"}"#,
            #"{"type":"Turn","turn_order":1,"end_of_turn":false,"transcript":"fl"}"#,
            #"{"type":"Turn","turn_order":1,"end_of_turn":true,"transcript":"flushed by the commit"}"#,
            #"{"type":"Termination","audio_duration_seconds":3.0,"session_duration_seconds":4.0}"#,
        ].flatMap { try decoder.decode(json: $0) }

        #expect(events == [
            .ready,
            .transcription(.committedTranscript("ended before the stop")),
            .transcription(.committedTranscript("flushed by the commit")),
            .transcription(.finalizationCompleted),
            .terminated,
        ])
    }

    @Test func surfacesServerErrors() {
        var decoder = AssemblyAIRealtimeDecoder()
        #expect(throws: RealtimeSessionError.server(message: "AssemblyAI realtime error (3007): Audio transmission rate exceeded")) {
            try decoder.decode(json: #"{"type":"Error","error_code":3007,"error":"Audio transmission rate exceeded"}"#)
        }
    }
}
