import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(OSLog)
import OSLog
#endif

public actor MAIRealtimeSession {
    public static let sampleRate = 16_000

    private static let provider = "MAI realtime"
    private let configuration: MAIRealtimeSessionConfiguration
    private let connection: RealtimeWebSocketConnection<MAIRealtimeMessage>

    public init(configuration: MAIRealtimeSessionConfiguration) {
        self.configuration = configuration
        connection = RealtimeWebSocketConnection(
            providerName: Self.provider,
            logger: Logger(subsystem: "SpeechKit", category: "MAIRealtimeSession"),
            session: SpeechKitURLSessionFactory.realtimeSession(for: configuration.access),
            relay: configuration.access.relay,
            decodeEvent: MAIRealtimeAPI.decode,
            isReadyEvent: { $0 == .sessionUpdated },
            alreadyConnectedError: RealtimeSessionError.alreadyConnected(provider: Self.provider),
            notConnectedError: RealtimeSessionError.notConnected(provider: Self.provider),
            invalidMessageError: { _ in SpeechKitError.invalidResponse }
        )
    }

    public func connect() async throws -> some AsyncSequence<MAIRealtimeEvent, any Error> & Sendable {
        try await connection.connect(
            request: request(), initialMessage: connection.encodeMessage(MAIRealtimeAPI.SessionUpdate(configuration))
        ).compactMap(\.event)
    }

    public func waitUntilReady() async throws {
        try await connection.closingWhenCancelled { try await $0.waitUntilReady() }
    }

    public func sendAudioChunk(_ audioData: Data) async throws {
        try await send(MAIRealtimeAPI.AppendAudio(audioData))
    }

    public func requestCommit() async throws {
        try await send(MAIRealtimeAPI.AppendAudio(MAIRealtimeAPI.shortestAudio))
        try await send(MAIRealtimeAPI.Commit())
    }

    public func disconnect() async {
        await connection.disconnect()
    }

    nonisolated func request() throws -> URLRequest {
        try configuration.access.maiRelay().request(
            percentEncodedPath: "/mai/v1/realtime", percentEncodedQuery: "intent=transcription", webSocket: true
        )
    }

    private func send(_ payload: some Encodable & Sendable) async throws {
        let message = try connection.encodeMessage(payload)
        try await connection.closingWhenCancelled {
            try await $0.waitUntilReady()
            try await $0.send(message)
        }
    }
}
