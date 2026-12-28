import Foundation

public actor OpenAIRealtimeSession: RealtimeTranscriptionSession {
    public nonisolated var sampleRate: Int { OpenAIRealtimeAPI.sampleRate }

    private static let endpoint = URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!
    private let configuration: OpenAIRealtimeSessionConfiguration
    private let connection: RealtimeWebSocketConnection

    public init(configuration: OpenAIRealtimeSessionConfiguration) {
        self.configuration = configuration
        connection = RealtimeWebSocketConnection(provider: "OpenAI realtime", access: configuration.access)
    }

    public func connectTranscription() async throws -> AsyncThrowingStream<RealtimeTranscriptionEvent, Error> {
        try await connection.connect(
            webSocketRequest(),
            decoder: OpenAIRealtimeDecoder(),
            setup: OpenAIRealtimeAPI.SessionUpdate(configuration: configuration)
        )
    }

    public func sendAudioChunk(_ audioData: Data) async throws {
        guard !audioData.isEmpty else { return }
        try await connection.send(OpenAIRealtimeAPI.AppendAudio(audio: audioData.base64EncodedString()))
    }

    public func requestCommit() async throws {
        try await connection.send(OpenAIRealtimeAPI.CommitAudio())
    }

    public func disconnect() async {
        await connection.disconnect()
    }

    nonisolated func webSocketRequest() throws -> URLRequest {
        try configuration.access.webSocketRequest(upstream: Self.endpoint)
    }
}
