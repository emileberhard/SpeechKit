import Foundation
import Synchronization
import Testing
@testable import SpeechKit

@Suite(.timeLimit(.minutes(1)))
struct MAIRealtimeTests {
    @Test func theRouterRouteCarriesTheTranscriptionIntent() throws {
        let session = MAIRealtimeSession(configuration: .init(access: try .testRouter(), language: "sv"))
        let request = try session.request()
        #expect(request.url?.absoluteString == "wss://router.test/vendors/azure-mai/mai/v1/realtime?intent=transcription")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer llmr_test")
    }

    @Test func theSessionTurnsOffTurnDetectionAndNoiseReduction() throws {
        let configuration = MAIRealtimeSessionConfiguration(access: try .testRouter(), language: "sv")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let message = String(decoding: try encoder.encode(MAIRealtimeAPI.SessionUpdate(configuration)), as: UTF8.self)
        #expect(message == #"{"session":{"audio":{"input":{"format":{"rate":16000,"type":"audio/pcm"},"noise_reduction":null,"#
            + #""transcription":{"language":"sv","model":"mai-transcribe-2-streaming"},"turn_detection":null}},"type":"transcription"},"type":"session.update"}"#)
    }

    @Test func soundGoesOutAndEveryEventComesBackInOrder() async throws {
        struct Sent: Decodable {
            let type: String
            let audio: String?
        }
        let sent = Mutex<[Sent]>([])
        let server = try TestServer { connection in
            connection.write(WebSocketBytes.upgrade(for: connection.readRequest()))
            func receive() {
                guard let text = connection.readText(),
                      let message = try? JSONDecoder().decode(Sent.self, from: Data(text.utf8)) else { return }
                sent.withLock { $0.append(message) }
            }
            func answer(_ type: String, _ fields: String = "") {
                connection.write(WebSocketBytes.text(#"{"type":"\#(type)"\#(fields)}"#))
            }
            answer("session.created")
            receive()
            answer("session.updated")
            receive()
            let transcription = "conversation.item.input_audio_transcription"
            answer("input_audio_buffer.committed")
            answer("\(transcription).intermediate", #","intermediate":"Hej på""#)
            answer("\(transcription).intermediate", #","intermediate":"""#)
            answer("\(transcription).delta", #","delta":"Hej på dig.""#)
            receive()
            receive()
            answer("\(transcription).completed", #","transcript":"Hej på dig.""#)
            connection.readUntilClosed()
        }
        defer { server.stop() }

        let session = try Self.session(server)
        let events = try await session.connect()
        try await session.sendAudioChunk(Data([1, 2, 3, 4]))
        try await session.requestCommit()
        var received: [MAIRealtimeEvent] = []
        for try await event in events {
            received.append(event)
            if event == .completed { break }
        }
        await session.disconnect()

        #expect(received == [.provisional("Hej på"), .provisional(""), .finalized("Hej på dig."), .completed])
        sent.withLock { sent in
            #expect(sent.map(\.type) == [
                "session.update", "input_audio_buffer.append", "input_audio_buffer.append", "input_audio_buffer.commit"
            ])
            #expect(sent.compactMap(\.audio) == ["AQIDBA==", Data(count: 3_200).base64EncodedString()])
        }
    }

    @Test(arguments: [
        (#"{"type":"error","error":{"message":"Busy"}}"#, "Busy"),
        (#"{"type":"conversation.item.input_audio_transcription.failed"}"#, "conversation.item.input_audio_transcription.failed"),
    ])
    func aFailureEndsTheEvents(_ failure: String, _ expected: String) async throws {
        let server = try TestServer { connection in
            connection.write(WebSocketBytes.upgrade(for: connection.readRequest()))
            _ = connection.readText()
            connection.write(WebSocketBytes.text(#"{"type":"session.updated"}"#))
            _ = connection.readText()
            connection.write(WebSocketBytes.text(failure))
            connection.readUntilClosed()
        }
        defer { server.stop() }
        let error = try await #require(throws: SpeechKitError.self) {
            let session = try Self.session(server)
            let events = try await session.connect()
            try await session.sendAudioChunk(Data(count: 2))
            for try await _ in events {}
        }
        guard case .providerFailure(expected) = error else {
            Issue.record("Expected the provider's failure, got \(error)")
            return
        }
    }

    @Test func cancellingTheWaitForAnAnswerLeavesTheServer() async throws {
        let (asked, didAsk) = AsyncStream<Void>.makeStream()
        let (left, didLeave) = AsyncStream<Void>.makeStream()
        let server = try TestServer { connection in
            connection.write(WebSocketBytes.upgrade(for: connection.readRequest()))
            _ = connection.readText()
            didAsk.finish()
            connection.readUntilClosed()
            didLeave.finish()
        }
        defer { server.stop() }
        let session = try Self.session(server)
        let events = try await session.connect()
        let waiting = Task { try await session.waitUntilReady() }
        for await _ in asked {}
        waiting.cancel()
        await #expect(throws: (any Error).self) { try await waiting.value }
        for try await _ in events {}
        for await _ in left {}
    }

    @Test func anAttemptCancelledBeforeItStartsReachesNobody() async throws {
        let connections = Mutex(0)
        let server = try TestServer { connection in
            connections.withLock { $0 += 1 }
            connection.write(WebSocketBytes.upgrade(for: connection.readRequest()))
            _ = connection.readText()
            connection.write(WebSocketBytes.text(#"{"type":"session.updated"}"#))
            connection.readUntilClosed()
        }
        defer { server.stop() }
        let session = try Self.session(server)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await session.connect()
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }

        let events = try await session.connect()
        try await session.waitUntilReady()
        await session.disconnect()
        for try await _ in events {}
        #expect(connections.withLock { $0 } == 1)
    }

    @Test func soundOfferedByACancelledTaskIsNeverSent() async throws {
        let heard = Mutex<[String]>([])
        let (left, didLeave) = AsyncStream<Void>.makeStream()
        let server = try TestServer { connection in
            connection.write(WebSocketBytes.upgrade(for: connection.readRequest()))
            _ = connection.readText()
            connection.write(WebSocketBytes.text(#"{"type":"session.updated"}"#))
            while let text = connection.readText() { heard.withLock { $0.append(text) } }
            didLeave.finish()
        }
        defer { server.stop() }
        let session = try Self.session(server)
        let events = try await session.connect()
        try await session.waitUntilReady()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await session.sendAudioChunk(Data(count: 24))
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        for try await _ in events {}
        for await _ in left {}
        #expect(heard.withLock { $0 } == [])
    }

    private static func session(_ server: TestServer) throws -> MAIRealtimeSession {
        let router = try LLMRouter(origin: URL(string: "http://127.0.0.1:\(server.port)")!, key: "llmr_test")
        return MAIRealtimeSession(configuration: .init(access: .router(router), language: "sv"))
    }
}
