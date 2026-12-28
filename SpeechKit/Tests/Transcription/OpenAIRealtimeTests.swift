import Foundation
import Testing
@testable import SpeechKit

struct OpenAIRealtimeTests {
    @Test func buildsRealtimeWebSocketRequest() throws {
        let session = OpenAIRealtimeSession(configuration: try .init(access: .testRouter()))

        let request = try session.webSocketRequest()

        #expect(request.url?.absoluteString == "wss://router.test/vendors/openai/v1/realtime?intent=transcription")
        #expect(request.allHTTPHeaderFields == ["Authorization": "Bearer llmr_test"])
    }

    @Test func configuresRealtimeWhisperForHigherAccuracy() throws {
        let input = try audioInput(.init(
            access: .testRouter(), languageHints: ["sv"], transcriptionDelay: .high, noiseReduction: .nearField
        ))
        let format = try #require(input["format"] as? [String: Any])
        let transcription = try #require(input["transcription"] as? [String: Any])

        #expect(format["type"] as? String == "audio/pcm")
        #expect(format["rate"] as? Int == 24_000)
        #expect(transcription["model"] as? String == "gpt-realtime-whisper")
        #expect(transcription["language"] as? String == "sv")
        #expect(transcription["delay"] as? String == "high")
        #expect((input["noise_reduction"] as? [String: Any])?["type"] as? String == "near_field")
        #expect(input["turn_detection"] is NSNull)
    }

    @Test func configuresConservativeSemanticVADAndTheDictionary() throws {
        let input = try audioInput(.init(
            access: .testRouter(), modelID: "gpt-4o-mini-transcribe",
            customVocabulary: [" SpeechKit ", "Stockholm", ""], turnDetection: .semanticVAD(eagerness: .low)
        ))
        let transcription = try #require(input["transcription"] as? [String: Any])
        let turnDetection = try #require(input["turn_detection"] as? [String: Any])

        #expect(transcription["prompt"] as? String == "# Dictionary / Common Words\n- SpeechKit\n- Stockholm")
        #expect(transcription["delay"] == nil)
        #expect(input["noise_reduction"] == nil)
        #expect(turnDetection["type"] as? String == "semantic_vad")
        #expect(turnDetection["eagerness"] as? String == "low")
    }

    @Test func rejectsOptionsTheModelDoesNotSupport() throws {
        let access = try SpeechProviderAccess.testRouter()
        #expect(throws: SpeechKitError.self) {
            try OpenAIRealtimeSessionConfiguration(
                access: access, modelID: "gpt-realtime-whisper", turnDetection: .semanticVAD(eagerness: .low)
            )
        }
        #expect(throws: SpeechKitError.self) {
            try OpenAIRealtimeSessionConfiguration(access: access, modelID: "gpt-4o-transcribe", transcriptionDelay: .high)
        }
    }

    @Test func boundsTheCombinedPromptWithoutSplittingOrChangingCanonicalTerms() throws {
        let vocabulary = ["OpenAI", String(repeating: "x", count: 1_025), String(repeating: "e\u{301}", count: 600), "Stockholm"]
            + (0..<200).map { "ProjectTerm\($0)" }
        let configuration = try OpenAIRealtimeSessionConfiguration(access: .testRouter(),
            modelID: "gpt-4o-transcribe", customVocabulary: vocabulary, languageHints: ["en", "sv"])
        let prompt = try #require(configuration.transcriptionPrompt)
        #expect(prompt.unicodeScalars.count <= 1_024)
        #expect(prompt.hasPrefix("# Expected Languages\nen, sv\n\n# Dictionary / Common Words\n- OpenAI\n- Stockholm"))
        #expect(!prompt.contains(String(repeating: "x", count: 1_025)))
        #expect(!prompt.contains("e\u{301}"))
        let sent = prompt.components(separatedBy: "\n- ").dropFirst()
        #expect(sent.allSatisfy { vocabulary.contains($0) })
        #expect(sent.count < vocabulary.count)
        #expect(configuration.customVocabulary == vocabulary)
    }

    @Test(arguments: [
        ("gpt-4o-mini-transcribe", ["en", "sv"], nil, "# Expected Languages\nen, sv"),
        ("gpt-4o-mini-transcribe", ["sv"], "sv", nil),
        ("whisper-1", ["en", "sv"], nil, nil),
        ("gpt-realtime-whisper", ["en", "sv"], nil, nil),
    ] as [(String, [String], String?, String?)])
    func pinsOneLanguageAndPromptsSeveral(modelID: String, hints: [String], language: String?, prompt: String?) throws {
        let input = try audioInput(.init(access: .testRouter(), modelID: modelID, languageHints: hints))
        let transcription = try #require(input["transcription"] as? [String: Any])

        #expect(transcription["language"] as? String == language)
        #expect(transcription["prompt"] as? String == prompt)
    }

    @Test func aFailedTranscriptionEndsWithTheProvidersReason() {
        var decoder = OpenAIRealtimeDecoder()
        #expect(throws: RealtimeSessionError.server(message: "OpenAI realtime error: could not transcribe transcription_error audio_unintelligible")) {
            try decoder.decode(json: #"{"type":"conversation.item.input_audio_transcription.failed","item_id":"a","error":{"type":"transcription_error","code":"audio_unintelligible","message":"could not transcribe"}}"#)
        }
    }

    @Test func becomesReadyOnceTheSessionIsConfigured() throws {
        var decoder = OpenAIRealtimeDecoder()
        #expect(try decoder.decode(json: #"{"type":"session.created","session":{"id":"s"}}"#).isEmpty)
        #expect(try decoder.decode(json: #"{"type":"session.updated","session":{"id":"s"}}"#) == [.ready])
    }

    @Test func finalizesOnlyTheExplicitCommitInItemOrder() throws {
        var decoder = OpenAIRealtimeDecoder()
        for message in [started("a"), stopped("a"), committed("a"), started("b"), delta("b"), committed("b")] {
            #expect(try decoder.decode(json: message).isEmpty)
        }

        #expect(try decoder.decode(json: completed("b", "second")).isEmpty)
        #expect(try decoder.decode(json: completed("a", "first")) == .finalized("first", "second"))
    }

    @Test func waitsForEveryItemPendingAtTheStop() throws {
        var decoder = OpenAIRealtimeDecoder()
        for message in [stopped("a"), committed("a"), committed("b")] { _ = try decoder.decode(json: message) }

        #expect(try decoder.decode(json: completed("a", "first")) == .committed("first"))
        #expect(try decoder.decode(json: completed("b", "")) == .finalized(""))
    }

    @Test func voiceActivityCommitsNeverFinalize() throws {
        var decoder = OpenAIRealtimeDecoder()
        for message in [stopped("a"), committed("a")] { _ = try decoder.decode(json: message) }

        #expect(try decoder.decode(json: completed("a", "vad")) == .committed("vad"))
    }

    @Test func emptyCommitAfterVoiceActivityFinalizesOnceEarlierItemsComplete() throws {
        var decoder = OpenAIRealtimeDecoder()
        for message in [started("a"), stopped("a"), committed("a")] { _ = try decoder.decode(json: message) }

        #expect(try decoder.decode(json: rejectedCommit()).isEmpty)
        #expect(try decoder.decode(json: completed("a", "all of it")) == .finalized("all of it"))
    }

    @Test func rejectedCommitDuringSpeechFails() throws {
        var decoder = OpenAIRealtimeDecoder()
        _ = try decoder.decode(json: started("a"))

        #expect(throws: RealtimeSessionError.server(message: "OpenAI realtime error: buffer empty invalid_request_error")) {
            try decoder.decode(json: rejectedCommit())
        }
    }

    @Test func otherErrorsFail() {
        var decoder = OpenAIRealtimeDecoder()
        #expect(throws: RealtimeSessionError.server(message: "OpenAI realtime error: boom server_error")) {
            try decoder.decode(json: #"{"type":"error","error":{"type":"server_error","message":"boom","event_id":"other"}}"#)
        }
    }

    private func audioInput(_ configuration: OpenAIRealtimeSessionConfiguration) throws -> [String: Any] {
        let update = try jsonObject(OpenAIRealtimeAPI.SessionUpdate(configuration: configuration))
        #expect(update["type"] as? String == "session.update")
        let session = try #require(update["session"] as? [String: Any])
        #expect(session["type"] as? String == "transcription")
        return try #require((session["audio"] as? [String: Any])?["input"] as? [String: Any])
    }

    private func started(_ item: String) -> String {
        #"{"type":"input_audio_buffer.speech_started","audio_start_ms":0,"item_id":"\#(item)"}"#
    }

    private func stopped(_ item: String) -> String {
        #"{"type":"input_audio_buffer.speech_stopped","audio_end_ms":900,"item_id":"\#(item)"}"#
    }

    private func committed(_ item: String) -> String {
        #"{"type":"input_audio_buffer.committed","previous_item_id":null,"item_id":"\#(item)"}"#
    }

    private func delta(_ item: String) -> String {
        #"{"type":"conversation.item.input_audio_transcription.delta","item_id":"\#(item)","content_index":0,"delta":"Hej"}"#
    }

    private func completed(_ item: String, _ text: String) -> String {
        #"{"type":"conversation.item.input_audio_transcription.completed","item_id":"\#(item)","content_index":0,"transcript":"\#(text)"}"#
    }

    private func rejectedCommit() throws -> String {
        let commit = try jsonObject(OpenAIRealtimeAPI.CommitAudio())
        #expect(commit["type"] as? String == "input_audio_buffer.commit")
        let id = try #require(commit["event_id"] as? String)
        return #"{"type":"error","error":{"type":"invalid_request_error","message":"buffer empty","event_id":"\#(id)"}}"#
    }
}
