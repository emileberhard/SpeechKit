import Foundation
import Testing
@testable import SpeechKit

extension ProviderHTTPTests {
    @Test(arguments: [false, true])
    func providersUseTheirAccessTransportAndShareItsSessions(router: Bool) async throws {
        respond { request, _ in
            let body: String
            if request.url?.path.hasSuffix(":generateContent") == true {
                body = #"{"candidates":[{"content":{"parts":[{"text":"Hej Stockholm."}]}}]}"#
            } else if request.url?.path.hasSuffix(":transcribe") == true {
                body = #"{"combinedPhrases":[{"text":"Hej Stockholm."}]}"#
            } else {
                body = #"{"text":"Hej Stockholm."}"#
            }
            return Self.response(for: request, body: Data(body.utf8))
        }
        func access(_ provider: String) throws -> SpeechProviderAccess {
            try router ? routerAccess() : relayAccess(provider)
        }

        let openAI = OpenAITranscriptionProvider(configuration: try .init(access: access("openai"), model: "gpt-4o-transcribe"))
        let gemini = GeminiTranscriptionProvider(configuration: try .init(access: access("gemini")))
        #expect(try await openAI.transcribe(Self.transcriptionRequest(fileExtension: "m4a")).text == "Hej Stockholm.")
        #expect(try await gemini.transcribe(Self.transcriptionRequest(fileExtension: "wav")).text == "Hej Stockholm.")

        let azureAccess = try access("azure")
        let azure = AzureSpeechTranscriptionProvider(configuration: try .init(access: azureAccess))
        #expect(try await azure.transcribe(Self.transcriptionRequest(fileExtension: "wav")).text == "Hej Stockholm.")
        #expect(try azureAccess.azureSpeechRelay().transport === transport)
        try #require(requests.count == 3)
        if router {
            #expect(requests.allSatisfy { $0.url?.host == "router.test" })
        } else {
            #expect(requests.map(\.url?.absoluteString) == [
                "https://gateway.test:8787/speech/openai/v1/audio/transcriptions",
                "https://gateway.test:8787/speech/gemini/v1beta/models/gemini-3.5-flash:generateContent",
                "https://gateway.test:8787/speech/azure/speechtotext/transcriptions:transcribe?api-version=2025-10-15",
            ])
            for request in requests {
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer rc1.installation")
                #expect(request.value(forHTTPHeaderField: "Ocp-Apim-Subscription-Key") == nil)
            }
        }
        let relay = try access("openai")
        #expect(SpeechKitURLSessionFactory.batchSession(for: relay).configuration.waitsForConnectivity == false)
        #expect(SpeechKitURLSessionFactory.batchSession(for: relay) === SpeechKitURLSessionFactory.batchSession(for: relay))
        #expect(SpeechKitURLSessionFactory.realtimeSession(for: relay) !== SpeechKitURLSessionFactory.batchSession(for: relay))
    }

    @Test(arguments: [
        #"{"candidates":[{"content":{"parts":[{"text":"Hej"}]},"finishReason":"MAX_TOKENS"}]}"#,
        #"{"candidates":[{"finishReason":"SAFETY"}]}"#,
        #"{"promptFeedback":{"blockReason":"OTHER"}}"#,
    ])
    func geminiRepliesThatStoppedEarlyAreFailures(reply: String) async throws {
        respond { request, _ in Self.response(for: request, body: Data(reply.utf8)) }
        let gemini = GeminiTranscriptionProvider(configuration: try .init(access: relayAccess("gemini")))
        let request = try Self.transcriptionRequest(fileExtension: "wav")
        let error = try await #require(throws: SpeechKitError.self) { try await gemini.transcribe(request) }
        guard case .providerFailure = error else {
            Issue.record("Expected an incomplete reply, got \(error)")
            return
        }
    }

    @Test func relayMarkedHTTPRejectionsBecomeTypedRelayErrors() async throws {
        respond { request, _ in
            Self.relayRejection(for: request, kind: "capacity", status: 429)
        }

        let relayed = try await #require(throws: SpeechKitError.self) {
            _ = try await OpenAITranscriptionProvider(
                configuration: try .init(access: relayAccess("openai"), model: "gpt-4o-transcribe")
            ).transcribe(Self.transcriptionRequest(fileExtension: "m4a"))
        }
        guard case .relayRejected("capacity") = relayed else {
            Issue.record("Expected the relay rejection, got \(relayed)")
            return
        }

        let routed = try await #require(throws: SpeechKitError.self) {
            _ = try await OpenAITranscriptionProvider(
                configuration: try .init(access: routerAccess(), model: "gpt-4o-transcribe")
            ).transcribe(Self.transcriptionRequest(fileExtension: "m4a"))
        }
        guard case .httpFailure(429, _) = routed else {
            Issue.record("A router request must not read relay markers, got \(routed)")
            return
        }
    }

    @Test func azureProgressiveUploadReportsRelayRejectionsAndKeepsProviderTextOut() async throws {
        respond { request, _ in
            Self.relayRejection(for: request, kind: "requestTooLarge", status: 413)
        }

        let relayed = try await Self.progressiveFailure(access: relayAccess("azure"))
        guard case .relayRejected("requestTooLarge") = relayed else {
            Issue.record("Expected the relay rejection, got \(relayed)")
            return
        }

        let routed = try await Self.progressiveFailure(access: routerAccess())
        guard case .httpFailure(413, let body) = routed else {
            Issue.record("A router upload must not read relay markers, got \(routed)")
            return
        }
        #expect(!body.contains("sensitive"))
    }

    private static func progressiveFailure(access: SpeechProviderAccess) async throws -> SpeechKitError {
        let provider = AzureSpeechTranscriptionProvider(
            configuration: try .init(access: access)
        )
        let session = try await provider.startProgressiveTranscription(.init())
        return try await #require(throws: SpeechKitError.self) {
            try await session.appendAudio(Data(count: 3_200))
            _ = try await session.finish()
        }
    }

    private static func relayRejection(for request: URLRequest, kind: String, status: Int) -> (HTTPURLResponse, Data) {
        (
            HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["X-Speech-Relay-Rejection": kind, "Content-Type": "application/json"]
            )!,
            Data(#"{"error":"sensitive request text"}"#.utf8)
        )
    }
}
