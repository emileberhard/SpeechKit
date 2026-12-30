import Foundation
import Testing
@testable import SpeechKit

extension ProviderHTTPTests {
    private static let azureReply = Data(#"{"durationMilliseconds":4000,"combinedPhrases":[{"text":"Hello there. Bye."}],"phrases":[{"speaker":1,"offsetMilliseconds":80,"durationMilliseconds":1500,"text":"Hello there.","locale":"en","words":[{"text":"Hello","offsetMilliseconds":100,"durationMilliseconds":400},{"text":"there.","offsetMilliseconds":600,"durationMilliseconds":0}]},{"offsetMilliseconds":3000,"durationMilliseconds":2000,"text":"Bye.","locale":"en"}]}"#.utf8)

    @Test func azureKeepsItsOwnTurnTimesAndTurnsWithoutSpeakerOrWords() async throws {
        respond { request, _ in Self.response(for: request, body: Self.azureReply) }
        let provider = AzureSpeechTranscriptionProvider(configuration: try .init(access: routerAccess(), model: .maiTranscribe25))
        let transcript = try await provider.transcribeTimed(Self.transcriptionRequest(fileExtension: "wav"))
        #expect(transcript.result.text == "Hello there. Bye.")
        #expect(transcript.result.modelID == "MAI-Transcribe-2.5")
        #expect(transcript.turns == [
            .init(speaker: 1, range: .milliseconds(80)..<Duration.milliseconds(1_580), text: "Hello there.", words: [
                .init(text: "Hello", range: .milliseconds(100)..<Duration.milliseconds(500)),
                .init(text: "there.", range: .milliseconds(600)..<Duration.milliseconds(600))
            ]),
            .init(speaker: nil, range: .milliseconds(3_000)..<Duration.milliseconds(5_000), text: "Bye.", words: [])
        ])
        let request = try #require(requests.first)
        let form = String(decoding: try request.bodyData(), as: UTF8.self)
        #expect(form.contains(#""diarization":{"enabled":true}"#))
        #expect(form.contains(#""timestamps":"word""#))
        #expect(request.timeoutInterval == 300)
    }

    @Test func scribeTurnsFollowTheSpeakerAndKeepTheSpacing() async throws {
        let reply = Data(#"{"language_code":"swe","text":"Hej du. Nej! Ja","words":[{"text":"Hej","start":0.1,"end":0.3,"type":"word","speaker_id":"speaker_4"},{"text":" ","start":0.3,"end":2.5,"type":"spacing","speaker_id":"speaker_4"},{"text":"du.","start":2.5,"end":2.8,"type":"word","speaker_id":"speaker_4"},{"text":" ","start":2.8,"end":3,"type":"spacing","speaker_id":"speaker_1"},{"text":"Nej!","start":3,"end":3.2,"type":"word","speaker_id":"speaker_1"},{"text":" ","type":"spacing"},{"text":"Ja","start":4,"end":4.2,"type":"word"}]}"#.utf8)
        respond { request, _ in Self.response(for: request, body: reply) }
        let transcript = try await ElevenLabsTranscriptionProvider(configuration: .init(access: routerAccess()))
            .transcribeTimed(Self.transcriptionRequest(fileExtension: "wav"))
        #expect(transcript.result.text == "Hej du. Nej! Ja")
        #expect(transcript.result.languageCode == "swe")
        #expect(transcript.turns.map(\.speaker) == [0, 1, nil])
        #expect(transcript.turns.map(\.text) == ["Hej du.", "Nej!", "Ja"])
        #expect(transcript.turns[0].range == .milliseconds(100)..<Duration.milliseconds(2_800))
        #expect(transcript.turns[0].words.map(\.text) == ["Hej", "du."])
        let request = try #require(requests.first)
        let form = String(decoding: try request.bodyData(), as: UTF8.self)
        #expect(form.contains("name=\"diarize\"\r\n\r\ntrue"))
        #expect(form.contains("name=\"tag_audio_events\"\r\n\r\nfalse"))
        #expect(request.timeoutInterval == 300)
    }

    @Test func scribeWordsWithoutTimesStayInTheWholeText() async throws {
        let reply = Data(#"{"text":"Ett två. Tre","words":[{"text":"Ett","start":1,"end":1.5,"type":"word","speaker_id":"a"},{"text":" ","type":"spacing"},{"text":"två.","start":null,"end":null,"type":"word","speaker_id":"a"},{"text":"Tre","type":"word","speaker_id":"b"}]}"#.utf8)
        respond { request, _ in Self.response(for: request, body: reply) }
        let transcript = try await ElevenLabsTranscriptionProvider(configuration: .init(access: routerAccess()))
            .transcribeTimed(Self.transcriptionRequest(fileExtension: "wav"))
        #expect(transcript.result.text == "Ett två. Tre")
        #expect(transcript.turns == [.init(
            speaker: 0, range: .seconds(1)..<Duration.milliseconds(1_500), text: "Ett två.",
            words: [.init(text: "Ett", range: .seconds(1)..<Duration.milliseconds(1_500))]
        )])
    }

    @Test func aBusyProviderIsAskedAgainWhenItSaysSo() async throws {
        respond { request, attempt in
            attempt < 3
                ? Self.response(for: request, statusCode: attempt == 1 ? 429 : 503, headers: ["Retry-After": "0"])
                : Self.response(for: request, body: Self.azureReply)
        }
        let provider = AzureSpeechTranscriptionProvider(configuration: try .init(access: routerAccess()))
        #expect(try await provider.transcribeTimed(Self.transcriptionRequest(fileExtension: "wav")).turns.count == 2)
        #expect(requests.count == 3)
    }

    @Test(arguments: [(400, "0", 1), (503, "3600", 1), (503, "Fri, 01 Jan 2100 00:00:00 GMT", 1), (503, "0", 5)])
    func givingUpKeepsTheProvidersAnswer(statusCode: Int, retryAfter: String, attempts: Int) async throws {
        respond { request, _ in Self.response(for: request, statusCode: statusCode, headers: ["Retry-After": retryAfter]) }
        let provider = try ElevenLabsTranscriptionProvider(configuration: .init(access: routerAccess()))
        let error = try await #require(throws: SpeechKitError.self) {
            try await provider.transcribeTimed(Self.transcriptionRequest(fileExtension: "wav"))
        }
        guard case .httpFailure(statusCode, _) = error else { throw error }
        #expect(requests.count == attempts)
    }

    @Test func aLostReplyIsNeverSentTwice() async throws {
        respond { _, _ in throw URLError(.networkConnectionLost) }
        let provider = try ElevenLabsTranscriptionProvider(configuration: .init(access: routerAccess()))
        await #expect(throws: URLError.self) { try await provider.transcribeTimed(Self.transcriptionRequest(fileExtension: "wav")) }
        #expect(requests.count == 1)
    }
}
