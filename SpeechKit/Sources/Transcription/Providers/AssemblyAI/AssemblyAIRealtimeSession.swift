import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(OSLog)
import OSLog
#endif

public actor AssemblyAIRealtimeSession: RealtimeTranscriptionSession {
    public nonisolated var sampleRate: Int { 16_000 }

    private static let provider = "AssemblyAI realtime"
    private static let endpoint = URL(string: "wss://streaming.assemblyai.com/v3/ws")!
    private let logger = Logger(subsystem: "SpeechKit", category: "AssemblyAIRealtimeSession")
    private let configuration: AssemblyAIRealtimeSessionConfiguration
    private let connection: RealtimeWebSocketConnection<[RealtimeServerEvent]>
    private var hasCommitted = false

    public init(configuration: AssemblyAIRealtimeSessionConfiguration) {
        self.configuration = configuration
        connection = RealtimeWebSocketConnection(provider: Self.provider, access: configuration.access, decoder: AssemblyAIRealtimeDecoder(), pingInterval: nil)
    }

    public func connectTranscription() async throws -> AsyncThrowingStream<RealtimeTranscriptionEvent, Error> {
        let stream = try await connection.transcription(webSocketRequest())
        hasCommitted = false
        return stream
    }

    public func sendAudioChunk(_ audioData: Data) async throws {
        guard !audioData.isEmpty else { return }
        guard !hasCommitted else { throw RealtimeSessionError.alreadyCommitted(provider: Self.provider) }
        try await connection.waitUntilReady()
        try await connection.send(.data(audioData))
    }

    public func requestCommit() async throws {
        guard !hasCommitted else { throw RealtimeSessionError.alreadyCommitted(provider: Self.provider) }
        hasCommitted = true
        try await connection.sendWhenReady(AssemblyAIRealtimeCommand.forceEndpoint)
        try await connection.sendWhenReady(AssemblyAIRealtimeCommand.terminate)
    }

    public func disconnect() async {
        if !hasCommitted, await connection.isReady {
            do {
                try await connection.sendWhenReady(AssemblyAIRealtimeCommand.terminate)
                if try await !connection.waitUntilTerminal(timeout: .seconds(5)) {
                    logger.warning("Timed out waiting for AssemblyAI realtime termination")
                }
            } catch {
                logger.warning("AssemblyAI realtime termination failed: \(String(describing: error), privacy: .public)")
            }
        }

        await connection.disconnect()
        hasCommitted = false
    }

    nonisolated func webSocketRequest() throws -> URLRequest {
        var queryItems = [
            URLQueryItem(name: "sample_rate", value: String(sampleRate)),
            URLQueryItem(name: "speech_model", value: "universal-3-5-pro"),
            URLQueryItem(name: "mode", value: "balanced"),
        ]
        for (name, values) in [("language_codes", configuration.languageHints), ("keyterms_prompt", configuration.keyterms)]
        where !values.isEmpty {
            queryItems.append(URLQueryItem(name: name, value: String(decoding: try JSONEncoder().encode(values), as: UTF8.self)))
        }

        return try configuration.access.webSocketRequest(upstream: Self.endpoint.appending(queryItems: queryItems))
    }
}
