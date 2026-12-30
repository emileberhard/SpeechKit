import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(OSLog)
import OSLog
#endif
import Testing
@testable import SpeechKit

@Suite(.timeLimit(.minutes(1)))
struct RealtimeWebSocketTests {
    @Test func disconnectingCannotEndTheNextStream() async throws {
        func reconnect(
            _ connection: isolated RealtimeWebSocketConnection<Data>,
            to request: URLRequest
        ) async throws -> AsyncThrowingStream<Data, Error> {
            _ = try await connection.connect(request: request)
            connection.disconnect()
            return try await connection.connect(request: request, initialMessage: "setup")
        }

        let server = try TestServer { connection in
            connection.write(WebSocketBytes.upgrade(for: connection.readRequest()) + WebSocketBytes.text("ok"))
            connection.readUntilClosed()
        }
        defer { server.stop() }
        let connection = Self.connection()
        let request = server.webSocketRequest
        let stream = try await reconnect(connection, to: request)
        var events = stream.makeAsyncIterator()
        let received = try await events.next()
        await connection.disconnect()
        #expect(received == Data("ok".utf8))
    }

    @Test func surfacesARejectedWebSocketUpgradeAsItsHTTPStatus() async throws {
        let error = try await Self.webSocketFailure(relay: Self.relay) { _ in
            Data("HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        guard case .webSocketHandshakeFailed(401) = error else {
            Issue.record("Expected the upgrade status, got \(error)")
            return
        }
    }

    @Test func surfacesTheServerCloseCodeAndReason() async throws {
        let error = try await Self.webSocketFailure(relay: Self.relay) { request in
            WebSocketBytes.upgrade(for: request) + WebSocketBytes.close(code: 4403, reason: "notPermitted")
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
            WebSocketBytes.upgrade(for: request)
                + WebSocketBytes.close(code: 4401, reason: "speech-relay-rejection:unauthorized")
        }

        let relayedUpgrade = try await Self.webSocketFailure(relay: Self.relay, respond: refusedUpgrade)
        guard case .relayRejected("providerNotConfigured") = relayedUpgrade else {
            Issue.record("Expected the relay rejection, got \(relayedUpgrade)")
            return
        }
        let relayedClose = try await Self.webSocketFailure(relay: Self.relay, respond: closed)
        guard case .relayRejected("unauthorized") = relayedClose else {
            Issue.record("Expected the relay rejection, got \(relayedClose)")
            return
        }

        let routedUpgrade = try await Self.webSocketFailure(relay: nil, respond: refusedUpgrade)
        guard case .webSocketHandshakeFailed(503) = routedUpgrade else {
            Issue.record("A router connection must not read relay markers, got \(routedUpgrade)")
            return
        }
        let routedClose = try await Self.webSocketFailure(relay: nil, respond: closed)
        guard case .webSocketClosed(4401, "speech-relay-rejection:unauthorized") = routedClose else {
            Issue.record("A router connection must not read relay markers, got \(routedClose)")
            return
        }
    }

    @Test func aMessageCutInsideALetterArrivesWhole() async throws {
        let text = "Hej på dig, åäö"
        let frame = WebSocketBytes.text(text)
        let cut = frame.firstRange(of: Data("å".utf8))!.lowerBound + 1
        let messages = try await Self.messages(1) { connection in
            connection.write(frame.prefix(cut))
            connection.pause()
            connection.write(frame.suffix(from: cut))
        }
        #expect(messages == [text])
    }

    @Test func fragmentsBecomeOneMessage() async throws {
        let text = Data("på".utf8)
        let messages = try await Self.messages(1) { connection in
            connection.write(WebSocketBytes.text(text.prefix(2), isFinal: false))
            connection.pause()
            connection.write(WebSocketBytes.text(text.suffix(from: 2), opcode: 0))
        }
        #expect(messages == ["på"])
    }

    @Test func messagesSentTogetherArriveSeparatelyAndInOrder() async throws {
        let long = String(repeating: "å", count: 300_000)
        let messages = try await Self.messages(3) { connection in
            connection.write(WebSocketBytes.text("one") + WebSocketBytes.text(long) + WebSocketBytes.text("three"))
        }
        #expect(messages == ["one", long, "three"])
    }

    @Test func whatArrivedBeforeTheCloseIsDelivered() async throws {
        let server = try TestServer { connection in
            connection.write(
                WebSocketBytes.upgrade(for: connection.readRequest()) + WebSocketBytes.text("last words")
                    + WebSocketBytes.close(code: 1011, reason: "")
            )
            connection.readUntilClosed()
        }
        defer { server.stop() }
        var received: [String] = []
        let error = try await #require(throws: SpeechKitError.self) {
            for try await message in try await Self.connection().connect(request: server.webSocketRequest) {
                received.append(String(decoding: message, as: UTF8.self))
            }
        }
        #expect(received == ["last words"])
        guard case .webSocketClosed(1011, _) = error else {
            Issue.record("Expected the close code, got \(error)")
            return
        }
    }

    @Test func aPingThatTheServerNeverAnswersDoesNotHideWhatItSaidLast() async throws {
        let server = try TestServer { connection in
            connection.write(WebSocketBytes.upgrade(for: connection.readRequest()))
            _ = connection.read()
            connection.write(WebSocketBytes.text("last words") + WebSocketBytes.close(code: 1011, reason: ""))
            connection.readUntilClosed()
        }
        defer { server.stop() }
        var received: [String] = []
        let error = try await #require(throws: SpeechKitError.self) {
            let connection = Self.connection(pingInterval: .milliseconds(20))
            for try await message in try await connection.connect(request: server.webSocketRequest) {
                received.append(String(decoding: message, as: UTF8.self))
            }
        }
        #expect(received == ["last words"])
        guard case .webSocketClosed(1011, _) = error else {
            Issue.record("Expected the close code, got \(error)")
            return
        }
    }

    @Test func aServerThatNeverAnswersTheUpgradeTimesOutAndIsLeft() async throws {
        let (left, didLeave) = AsyncStream<Void>.makeStream()
        let server = try TestServer { connection in
            connection.readUntilClosed()
            didLeave.finish()
        }
        defer { server.stop() }
        let connection = Self.connection(timeout: 1)
        await #expect(throws: (any Error).self) {
            for try await _ in try await connection.connect(request: server.webSocketRequest) {}
        }
        for await _ in left {}
    }

    @Test func disconnectingDuringTheUpgradeEndsTheWaitAndLeavesTheServer() async throws {
        let (asked, didAsk) = AsyncStream<Void>.makeStream()
        let (left, didLeave) = AsyncStream<Void>.makeStream()
        let server = try TestServer { connection in
            _ = connection.readRequest()
            didAsk.finish()
            connection.readUntilClosed()
            didLeave.finish()
        }
        defer { server.stop() }
        let connection = Self.connection()
        let events = try await connection.connect(request: server.webSocketRequest)
        let waiting = Task { try await connection.waitUntilReady() }
        for await _ in asked {}
        await connection.disconnect()
        await #expect(throws: (any Error).self) { try await waiting.value }
        for try await _ in events {}
        for await _ in left {}
    }

    @Test func aRefusedConnectionFailsAtOnce() async throws {
        let server = try TestServer { _ in }
        server.stop()
        await #expect(throws: (any Error).self) {
            for try await _ in try await Self.connection(timeout: 2).connect(request: server.webSocketRequest) {}
        }
    }

    private static func messages(
        _ count: Int, send: @escaping @Sendable (TestServer.Connection) -> Void
    ) async throws -> [String] {
        let server = try TestServer { connection in
            connection.write(WebSocketBytes.upgrade(for: connection.readRequest()))
            send(connection)
            connection.readUntilClosed()
        }
        defer { server.stop() }
        let connection = connection()
        var events = try await connection.connect(request: server.webSocketRequest).makeAsyncIterator()
        var received: [String] = []
        while received.count < count, let message = try await events.next() {
            received.append(String(decoding: message, as: UTF8.self))
        }
        await connection.disconnect()
        return received
    }

    private static var relay: SpeechRelay {
        get throws {
            try SpeechRelay(baseURL: URL(string: "https://gateway.test:8787/speech/openai")!, bearerToken: "rc1.installation")
        }
    }

    private static func webSocketFailure(
        relay: SpeechRelay?,
        respond: @escaping @Sendable (String) -> Data
    ) async throws -> SpeechKitError {
        let server = try TestServer { connection in
            connection.write(respond(connection.readRequest()))
            connection.readUntilClosed()
        }
        defer { server.stop() }
        return try await #require(throws: SpeechKitError.self) {
            let connection = connection(relay: relay)
            let stream = try await connection.connect(request: server.webSocketRequest)
            for try await _ in stream {}
        }
    }

    private static func connection(
        relay: SpeechRelay? = nil, timeout: TimeInterval = 30, pingInterval: Duration? = nil
    ) -> RealtimeWebSocketConnection<Data> {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        return RealtimeWebSocketConnection(
            providerName: "Relay test",
            logger: Logger(subsystem: "SpeechKitTests", category: "SpeechRelayTests"),
            session: URLSession(configuration: configuration),
            relay: relay,
            decodeEvent: { $0 },
            isReadyEvent: { _ in true },
            alreadyConnectedError: SpeechKitError.invalidResponse,
            notConnectedError: SpeechKitError.invalidResponse,
            invalidMessageError: { SpeechKitError.providerFailure($0) },
            pingInterval: pingInterval
        )
    }
}

private extension TestServer {
    var webSocketRequest: URLRequest { URLRequest(url: URL(string: "ws://localhost:\(port)/")!) }
}
