import CryptoKit
import Foundation
import Network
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

    @Test func realtimeSessionsConnectThroughTheRelayWithoutProviderCredentials() throws {
        let openAI = try OpenAIRealtimeSession(configuration: .init(access: Self.relay("openai"))).webSocketRequest()
        let elevenLabs = try ElevenLabsRealtimeSession(
            configuration: .init(access: Self.relay("elevenlabs"), languageHints: ["sv"])
        ).webSocketRequest()
        let gemini = try GeminiRealtimeSession(configuration: .init(access: Self.relay("gemini"))).webSocketRequest()
        let assemblyAI = try AssemblyAIRealtimeSession(configuration: .init(access: Self.relay("assemblyai"))).webSocketRequest()

        #expect(openAI.url?.absoluteString == "wss://gateway.test:8787/speech/openai/v1/realtime?intent=transcription")
        #expect(
            gemini.url?.absoluteString
                == "wss://gateway.test:8787/speech/gemini/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        )
        #expect(elevenLabs.url?.path == "/speech/elevenlabs/v1/speech-to-text/realtime")
        #expect(elevenLabs.queryValue("language_code") == "sv")
        #expect(elevenLabs.queryValue("model_id") == "scribe_v2_realtime")
        #expect(assemblyAI.url?.path == "/speech/assemblyai/v3/ws")
        #expect(assemblyAI.queryValue("speech_model") == "universal-3-5-pro")

        for request in [openAI, elevenLabs, gemini, assemblyAI] {
            #expect(request.url?.scheme == "wss")
            #expect(request.url?.host == "gateway.test")
            #expect(request.url?.port == 8787)
            #expect(request.queryValue("key") == nil)
            #expect(request.allHTTPHeaderFields == ["Authorization": "Bearer rc1.installation"])
        }
    }

    @Test func plainHTTPRelayUsesPlainWebSocketAndIgnoresTrailingSlash() throws {
        let access = SpeechProviderAccess.relay(
            try SpeechRelay(baseURL: URL(string: "http://gateway.internal.test:8787/speech/openai/")!, bearerToken: "rc1.token")
        )
        let request = try OpenAIRealtimeSession(configuration: .init(access: access)).webSocketRequest()

        #expect(request.url?.absoluteString == "ws://gateway.internal.test:8787/speech/openai/v1/realtime?intent=transcription")
    }

    @Test func disconnectingCannotEndTheNextStream() async throws {
        func reconnect(
            _ connection: isolated RealtimeWebSocketConnection,
            to request: URLRequest
        ) async throws -> AsyncThrowingStream<RealtimeTranscriptionEvent, Error> {
            _ = try connection.connect(request, decoder: TextDecoder())
            connection.disconnect()
            return try await connection.connect(request, decoder: TextDecoder(), setup: ["setup"])
        }

        let server = try OneShotWebSocketServer { request in
            Self.upgradeResponse(for: request) + Data([0x81, 2]) + Data("ok".utf8)
        }
        let port = try await server.start()
        defer { server.stop() }
        let connection = RealtimeWebSocketConnection(provider: "Relay test", access: try .testRouter(), pingInterval: nil)
        let request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/")!)
        let stream = try await reconnect(connection, to: request)
        var events = stream.makeAsyncIterator()
        let received = try await events.next()
        await connection.disconnect()
        #expect(received == .committedTranscript("ok"))
    }

    @Test func surfacesARejectedWebSocketUpgradeAsItsHTTPStatus() async throws {
        let error = try await Self.webSocketFailure(access: Self.relay("openai")) { _ in
            Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        guard case .webSocketHandshakeFailed(401) = error else {
            Issue.record("Expected the upgrade status, got \(error)")
            return
        }
    }

    @Test func surfacesTheServerCloseCodeAndReason() async throws {
        let error = try await Self.webSocketFailure(access: Self.relay("openai")) { request in
            Self.upgradeResponse(for: request) + Self.closeFrame(code: 4403, reason: "notPermitted")
        }
        guard case .webSocketClosed(4403, "notPermitted") = error else {
            Issue.record("Expected the provider close, got \(error)")
            return
        }
    }

    @Test func relayMarkedWebSocketRejectionsBecomeTypedRelayErrors() async throws {
        let refusedUpgrade: @Sendable (String) -> Data = { _ in
            Data(
                "HTTP/1.1 503 Service Unavailable\r\nX-Speech-Relay-Rejection: providerNotConfigured\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8
            )
        }
        let closed: @Sendable (String) -> Data = { request in
            Self.upgradeResponse(for: request)
                + Self.closeFrame(code: 4401, reason: "speech-relay-rejection:unauthorized")
        }

        let relayedUpgrade = try await Self.webSocketFailure(access: Self.relay("openai"), respond: refusedUpgrade)
        guard case .relayRejected("providerNotConfigured") = relayedUpgrade else {
            Issue.record("Expected the relay rejection, got \(relayedUpgrade)")
            return
        }
        let relayedClose = try await Self.webSocketFailure(access: Self.relay("openai"), respond: closed)
        guard case .relayRejected("unauthorized") = relayedClose else {
            Issue.record("Expected the relay rejection, got \(relayedClose)")
            return
        }

        let routedUpgrade = try await Self.webSocketFailure(access: .testRouter(), respond: refusedUpgrade)
        guard case .webSocketHandshakeFailed(503) = routedUpgrade else {
            Issue.record("A router connection must not read relay markers, got \(routedUpgrade)")
            return
        }
        let routedClose = try await Self.webSocketFailure(access: .testRouter(), respond: closed)
        guard case .webSocketClosed(4401, "speech-relay-rejection:unauthorized") = routedClose else {
            Issue.record("A router connection must not read relay markers, got \(routedClose)")
            return
        }
    }

    private static func relay(_ provider: String) throws -> SpeechProviderAccess {
        .relay(try SpeechRelay(
            baseURL: URL(string: "https://gateway.test:8787/speech/\(provider)")!,
            bearerToken: "rc1.installation"
        ))
    }

    private static func webSocketFailure(
        access: SpeechProviderAccess,
        respond: @escaping @Sendable (String) -> Data
    ) async throws -> SpeechKitError {
        let server = try OneShotWebSocketServer(respond: respond)
        let port = try await server.start()
        defer { server.stop() }
        return try await #require(throws: SpeechKitError.self) {
            let connection = RealtimeWebSocketConnection(provider: "Relay test", access: access, pingInterval: nil)
            let stream = try await connection.connect(
                URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/")!), decoder: TextDecoder()
            )
            for try await _ in stream {}
        }
    }

    private static func upgradeResponse(for request: String) -> Data {
        let key = request
            .components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("sec-websocket-key:") }?
            .split(separator: ":", maxSplits: 1)
            .last?
            .trimmingCharacters(in: .whitespaces) ?? ""
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)))
            .base64EncodedString()
        return Data(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8
        )
    }

    private static func closeFrame(code: UInt16, reason: String) -> Data {
        let payload = Data([UInt8(code >> 8), UInt8(code & 0xFF)]) + Data(reason.utf8)
        return Data([0x88, UInt8(payload.count)]) + payload
    }
}

extension ProviderHTTPTests {
    @Test(arguments: [false, true])
    func providersUseTheirAccessTransportAndShareItsSessions(router: Bool) async throws {
        respond { request, _ in
            let body: String
            if request.url?.path.hasSuffix(":transcribe") == true {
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
        #expect(try await openAI.transcribe(Self.transcriptionRequest(fileExtension: "m4a")).text == "Hej Stockholm.")

        let azureAccess = try access("azure")
        let azure = AzureSpeechTranscriptionProvider(configuration: try .init(access: azureAccess))
        #expect(try await azure.transcribe(Self.transcriptionRequest(fileExtension: "wav")).text == "Hej Stockholm.")
        #expect(try azureAccess.azureSpeechRelay().transport === transport)
        try #require(requests.count == 2)
        if router {
            #expect(requests.allSatisfy { $0.url?.host == "router.test" })
        } else {
            #expect(requests.map(\.url?.absoluteString) == [
                "https://gateway.test:8787/speech/openai/v1/audio/transcriptions",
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

private struct TextDecoder: RealtimeEventDecoder {
    func decode(_ message: Data) -> [RealtimeServerEvent] {
        [.ready, .transcription(.committedTranscript(String(decoding: message, as: UTF8.self)))]
    }
}

private final class OneShotWebSocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "SpeechKitTests.OneShotWebSocketServer")

    init(respond: @escaping @Sendable (String) -> Data) throws {
        listener = try NWListener(using: .tcp, on: .any)
        let queue = queue
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, _, _ in
                let request = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                connection.send(content: respond(request), completion: .contentProcessed { _ in })
            }
        }
    }

    func start() async throws -> UInt16 {
        let listener = listener
        return try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    if let port = listener.port?.rawValue {
                        continuation.resume(returning: port)
                    } else {
                        continuation.resume(throwing: SpeechKitError.invalidResponse)
                    }
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
    }
}
