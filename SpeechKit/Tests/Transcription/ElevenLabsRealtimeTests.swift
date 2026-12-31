import Foundation
import Synchronization
import Testing
@testable import SpeechKit

struct ElevenLabsRealtimeTests {
    @Test func buildsRealtimeWebSocketRequest() throws {
        let session = ElevenLabsRealtimeSession(configuration: try .init(
            access: .testRouter(), keyterms: [" SpeechKit ", "Stockholm", ""], languageHints: [" sv-SE ", "sv"], sampleRate: 24_000,
            includeTimestamps: false, vadSilenceThreshold: .milliseconds(600)
        ))

        let request = try session.webSocketRequest()

        #expect(request.url?.scheme == "wss")
        #expect(request.url?.host == "router.test")
        #expect(request.url?.path == "/vendors/elevenlabs/v1/speech-to-text/realtime")
        #expect(request.queryItems == [
            .init(name: "model_id", value: "scribe_v2_realtime"),
            .init(name: "include_timestamps", value: "false"),
            .init(name: "audio_format", value: "pcm_24000"),
            .init(name: "commit_strategy", value: "vad"),
            .init(name: "vad_silence_threshold_secs", value: "0.6"),
            .init(name: "vad_threshold", value: "0.4"),
            .init(name: "min_speech_duration_ms", value: "100"),
            .init(name: "min_silence_duration_ms", value: "100"),
            .init(name: "enable_logging", value: "true"),
            .init(name: "language_code", value: "sv"),
            .init(name: "keyterms", value: "SpeechKit"),
            .init(name: "keyterms", value: "Stockholm"),
        ])
        #expect(request.allHTTPHeaderFields == ["Authorization": "Bearer llmr_test"])
    }

    @Test(arguments: [
        (["sv", "en"], "Vi pratar svenska and English."),
        (["de", "fr"], "Vi pratar Deutsch and français."),
        (["de", "fr", "es", "pt", "it", "nl", "da", "no", "fi", "pl", "cs", "tr"], "de/fr/es/pt/it/nl/da/no/fi/pl/cs/tr"),
    ])
    func primesAutomaticDetectionForSeveralPreferredLanguages(hints: [String], context: String) throws {
        let configuration = try ElevenLabsRealtimeSessionConfiguration(access: .testRouter(), languageHints: hints)

        #expect(configuration.languageContext == context)
        #expect(try ElevenLabsRealtimeSession(configuration: configuration).webSocketRequest().queryValue("language_code") == nil)
    }

    @Test func aPinnedLanguageNeedsNoContext() throws {
        #expect(try ElevenLabsRealtimeSessionConfiguration(access: .testRouter(), languageHints: ["sv"]).languageContext == nil)
    }

    @Test func validatesAndFiltersRealtimeKeyterms() throws {
        let access = try SpeechProviderAccess.testRouter()
        for keyterms in [Array(repeating: "term", count: 51), ["twenty-one characters"]] {
            #expect(throws: SpeechKitError.self) {
                try ElevenLabsRealtimeSessionConfiguration(access: access, keyterms: keyterms)
            }
        }

        let compatible = ElevenLabsRealtimeSessionConfiguration.compatibleKeyterms(
            from: [" SpeechKit ", "", "twenty-one characters", "Stockholm"]
        )
        #expect(compatible == ["SpeechKit", "Stockholm"])
    }

    @Test func buildsAudioAndProviderAcceptedCommitMessages() throws {
        let audio = try jsonObject(ElevenLabsRealtimeAPI.InputAudioChunk(audioBase64: "AQI=", commit: false, sampleRate: 16_000, previousText: "Vi pratar"))
        let commit = try jsonObject(ElevenLabsRealtimeAPI.InputAudioChunk(audioBase64: "", commit: true, sampleRate: 16_000, previousText: nil))

        #expect(audio as NSDictionary == [
            "message_type": "input_audio_chunk", "audio_base_64": "AQI=", "commit": false, "sample_rate": 16_000, "previous_text": "Vi pratar",
        ])
        #expect(commit as NSDictionary == [
            "message_type": "input_audio_chunk", "audio_base_64": "", "commit": true, "sample_rate": 16_000,
        ])
    }

    @Test func finalizesOnThePlainCommitWithoutTimestamps() throws {
        var decoder = ElevenLabsRealtimeDecoder(includesTimestamps: false)
        #expect(try decoder.decode(json: #"{"message_type":"session_started","session_id":"s","config":{"sample_rate":16000}}"#) == [.ready])
        #expect(try decoder.decode(json: #"{"message_type":"partial_transcript","text":"h"}"#).isEmpty)
        #expect(try decoder.decode(json: #"{"message_type":"final_transcript","text":"hi"}"#).isEmpty)
        #expect(try decoder.decode(json: #"{"message_type":"committed_transcript","text":"hi"}"#) == .finalized("hi"))
        #expect(try decoder.decode(json: #"{"message_type":"committed_transcript","text":""}"#) == .finalized(""))
    }

    @Test func finalizesOnTheTimestampedCommitWhenTimestampsAreRequested() throws {
        let times = Mutex<[Range<Duration>]>([])
        let config = try ElevenLabsRealtimeSessionConfiguration(access: .testRouter(), includeTimestamps: false) { words in
            times.withLock { $0.append(contentsOf: words.map(\.range)) }
        }
        let request = try ElevenLabsRealtimeSession(configuration: config).webSocketRequest()
        #expect(request.queryValue("include_timestamps") == "true")
        #expect(request.queryValue("vad_silence_threshold_secs") == "3.0")
        var decoder = ElevenLabsRealtimeDecoder(includesTimestamps: config.includeTimestamps, onTimedWords: config.onTimedWords)
        #expect(try decoder.decode(json: #"{"message_type":"committed_transcript","text":"hi"}"#) == .committed("hi"))
        #expect(try decoder.decode(
            json: #"{"message_type":"committed_transcript_with_timestamps","text":"hi","language_code":"sv","words":null}"#
        ) == .finalized())
        #expect(try decoder.decode(json: #"""
            {"message_type":"committed_transcript_with_timestamps","words":[
                {"type":"spacing","text":" ","start":1,"end":2},
                {"type":"word","text":"hi","start":2,"end":2.5}
            ]}
            """#) == .finalized())
        #expect(times.withLock { $0 } == [Duration.seconds(2)..<Duration.milliseconds(2500)])
    }

    @Test func surfacesServerErrors() {
        var decoder = ElevenLabsRealtimeDecoder(includesTimestamps: false)
        #expect(throws: RealtimeSessionError.server(message: "ElevenLabs realtime rate_limited: Too many requests")) {
            try decoder.decode(json: #"{"message_type":"rate_limited","error":"Too many requests"}"#)
        }
    }
}
