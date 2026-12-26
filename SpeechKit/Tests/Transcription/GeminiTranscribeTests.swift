import Foundation
import Testing
@testable import SpeechKit

extension ProviderHTTPTests {
    @Test(arguments: [false, true])
    func transcribesThroughFilesAndStatelessInteraction(viaRelay: Bool) async throws {
        let prefix = viaRelay ? "/speech/gemini" : "/vendors/google"
        let upload = prefix + "/upload/v1beta/files"
        respond { request, _ in
            switch (request.url?.path, request.url?.query) {
            case (upload, nil):
                return Self.response(for: request, headers: [
                    "X-Goog-Upload-URL": "https://generativelanguage.googleapis.com/upload/v1beta/files?upload_id=abc&upload_protocol=resumable"
                ])
            case (upload, "upload_id=abc&upload_protocol=resumable"):
                return Self.response(for: request, body: Data(#"{"file":{"name":"files/test-file","uri":"https://files.test/test-file"}}"#.utf8))
            case (prefix + "/v1beta/interactions", nil):
                return Self.response(for: request, body: Data(#"{"steps":[{"content":[{"type":"text","text":"Hej Stockholm."}]}]}"#.utf8))
            case (prefix + "/v1beta/files/test-file", nil):
                return Self.response(for: request)
            default:
                return Self.response(for: request, statusCode: 404)
            }
        }

        let access = try viaRelay ? relayAccess("gemini") : routerAccess()
        let provider = GeminiTranscribeProvider(configuration: try .init(access: access, mode: .smart))
        let transcriptionRequest = try Self.transcriptionRequest(
            fileExtension: "wav",
            languageHints: ["sv", "en", "en-GB", "unknown", "SV"],
            customVocabulary: [" SpeechKit ", "Stockholm", ""]
        )
        let result = try await provider.transcribe(transcriptionRequest)

        #expect(result.text == "Hej Stockholm.")
        #expect(result.providerID == "gemini-transcribe")
        #expect(requests.map(\.url?.path) == [upload, upload, prefix + "/v1beta/interactions", prefix + "/v1beta/files/test-file"])
        #expect(requests.map(\.httpMethod) == ["POST", "POST", "POST", "DELETE"])
        for request in requests {
            if viaRelay {
                #expect(request.url?.host == "gateway.test")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer rc1.installation")
                #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == nil)
            } else {
                Self.expectOnlyRouterCredential(request)
                #expect(request.url?.host == "router.test")
            }
        }

        let interaction = try #require(requests.first { $0.url?.path == prefix + "/v1beta/interactions" })
        let body = try interaction.bodyData()
        let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(object["model"] as? String == "gemini-3.5-transcribe")
        #expect(object["store"] as? Bool == false)
        let input = try #require((object["input"] as? [[String: String]])?.first)
        #expect(input["uri"] == "https://files.test/test-file")

        let generation = try #require(object["generation_config"] as? [String: Any])
        let transcription = try #require(generation["transcription_config"] as? [String: Any])
        #expect(transcription["language_codes"] as? [String] == ["sv-SE", "en-US", "en-GB"])
        #expect(transcription["custom_vocabulary"] as? [String] == ["SpeechKit", "Stockholm"])
        #expect((transcription["mode"] as? [String: Any])?["type"] as? String == "smart")
    }

    @Test func refusesAnUploadSessionOnAnotherHost() async throws {
        respond { request, _ in
            return Self.response(
                for: request,
                headers: ["X-Goog-Upload-URL": "https://attacker.test/upload/v1beta/files?upload_id=abc"]
            )
        }

        let provider = GeminiTranscribeProvider(configuration: try .init(access: relayAccess("gemini")))
        let request = try Self.transcriptionRequest(fileExtension: "wav")
        let error = try await #require(throws: SpeechKitError.self) { try await provider.transcribe(request) }
        guard case .invalidResponse = error else {
            Issue.record("Expected an invalid upload response, got \(error)")
            return
        }
        #expect(requests.count == 1)
    }

    @Test func rejectsUnsupportedInstructionsBeforeUploading() async throws {
        respond { request, _ in Self.response(for: request) }
        let provider = GeminiTranscribeProvider(configuration: try .init(access: routerAccess()))
        let request = try Self.transcriptionRequest(fileExtension: "wav", instructions: "Translate to Swedish")
        let error = try await #require(throws: SpeechKitError.self) { try await provider.transcribe(request) }
        guard case .invalidRequest = error else {
            Issue.record("Expected an invalid request, got \(error)")
            return
        }
        #expect(requests.isEmpty)
    }
}
