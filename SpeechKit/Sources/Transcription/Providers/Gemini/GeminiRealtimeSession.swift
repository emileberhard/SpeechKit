import Foundation

public actor GeminiRealtimeSession: RealtimeTranscriptionSession {
    public nonisolated var sampleRate: Int { GeminiTranscribeAPI.sampleRate }

    private static let endpoint = URL(
        string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
    )!
    private let configuration: GeminiRealtimeSessionConfiguration
    private let connection: RealtimeWebSocketConnection
    private var hasStartedActivity = false

    public init(configuration: GeminiRealtimeSessionConfiguration) {
        self.configuration = configuration
        connection = RealtimeWebSocketConnection(provider: "Gemini realtime", access: configuration.access)
    }

    public func connectTranscription() async throws -> AsyncThrowingStream<RealtimeTranscriptionEvent, Error> {
        let stream = try await connection.connect(
            webSocketRequest(),
            decoder: GeminiRealtimeDecoder(),
            setup: GeminiRealtimeAPI.Setup(configuration: configuration)
        )
        hasStartedActivity = false
        return stream
    }

    public func sendAudioChunk(_ audioData: Data) async throws {
        guard !audioData.isEmpty else { return }

        if !hasStartedActivity {
            try await connection.send(GeminiRealtimeAPI.InputPayload(realtimeInput: .activityStart))
            hasStartedActivity = true
        }
        try await connection.send(GeminiRealtimeAPI.InputPayload(
            realtimeInput: .audio(data: audioData, mimeType: "audio/pcm;rate=\(sampleRate)")
        ))
    }

    public func requestCommit() async throws {
        guard hasStartedActivity else { return }

        try await connection.send(GeminiRealtimeAPI.InputPayload(realtimeInput: .activityEnd))
        hasStartedActivity = false
    }

    public func disconnect() async {
        await connection.disconnect()
        hasStartedActivity = false
    }

    nonisolated func webSocketRequest() throws -> URLRequest {
        try configuration.access.webSocketRequest(upstream: Self.endpoint)
    }
}
