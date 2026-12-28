import Foundation
import Testing
@testable import SpeechKit

extension SpeechProviderAccess {
    static func testRouter() throws -> SpeechProviderAccess {
        .router(try LLMRouter(origin: URL(string: "https://router.test")!, key: "llmr_test"))
    }
}

struct LLMRouterTests {
    @Test func rejectsOriginsAndKeysThatCannotBeSentSafely() {
        for origin in [
            "ftp://router.test",
            "https://user:secret@router.test",
            "https://router.test/v1",
            "https://router.test?key=value",
            "https://router.test#fragment",
        ] {
            #expect(throws: SpeechKitError.self) {
                try LLMRouter(origin: URL(string: origin)!, key: "llmr_test")
            }
        }
        for key in ["", "two words", "line\nbreak"] {
            #expect(throws: SpeechKitError.self) {
                try LLMRouter(origin: URL(string: "https://router.test")!, key: key)
            }
        }
    }

    @Test func refusesUpstreamsTheRouterDoesNotProxy() throws {
        let access = try SpeechProviderAccess.testRouter()
        #expect(throws: SpeechKitError.self) {
            try access.request(upstream: URL(string: "https://api.example.test/v1/audio")!)
        }
    }
}

extension ProviderHTTPTests {
    @Test func batchProvidersUseTheRouterRouteForTheirVendor() async throws {
        respond { request, _ in Self.response(for: request, statusCode: 503) }
        let access = try routerAccess()
        let wav = try Self.transcriptionRequest(fileExtension: "wav")
        let m4a = try Self.transcriptionRequest(
            fileExtension: "m4a",
            customVocabulary: [" SpeechKit ", "", String(repeating: "a", count: 51), "one two three four five six", "Stockholm"]
        )

        let providers: [(any TranscriptionProvider, TranscriptionRequest)] = [
            (OpenAITranscriptionProvider(configuration: try .init(access: access, model: "gpt-4o-transcribe")), m4a),
            (ElevenLabsTranscriptionProvider(configuration: .init(access: access)), m4a),
            (AzureSpeechTranscriptionProvider(configuration: try .init(access: access)), wav),
        ]
        for (provider, request) in providers {
            let error = try await #require(throws: SpeechKitError.self) { try await provider.transcribe(request) }
            guard case .httpFailure(503, _) = error else {
                Issue.record("Expected HTTP 503, got \(error)")
                return
            }
        }

        #expect(requests.map(\.url?.absoluteString) == [
            "https://router.test/v1/audio/transcriptions",
            "https://router.test/vendors/elevenlabs/v1/speech-to-text",
            "https://router.test/vendors/azure-speech/speechtotext/transcriptions:transcribe?api-version=2025-10-15",
        ])
        for request in requests {
            Self.expectOnlyRouterCredential(request)
        }
        let scribe = try #require(requests.first { $0.url?.lastPathComponent == "speech-to-text" })
        let form = String(decoding: try scribe.bodyData(), as: UTF8.self)
        let terms = form.components(separatedBy: "name=\"keyterms\"\r\n\r\n").dropFirst()
        #expect(terms.map { $0.components(separatedBy: "\r\n")[0] } == ["SpeechKit", "Stockholm"])
    }
}
