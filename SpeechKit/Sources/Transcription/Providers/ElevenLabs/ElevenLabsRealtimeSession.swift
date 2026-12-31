import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public actor ElevenLabsRealtimeSession: RealtimeTranscriptionSession {
    public nonisolated var sampleRate: Int { configuration.sampleRate }

    private static let endpoint = URL(string: "wss://api.elevenlabs.io/v1/speech-to-text/realtime")!
    private let configuration: ElevenLabsRealtimeSessionConfiguration
    private let connection: RealtimeWebSocketConnection<[RealtimeServerEvent]>
    private var hasSentAudio = false

    public init(configuration: ElevenLabsRealtimeSessionConfiguration) {
        self.configuration = configuration
        let decoder = ElevenLabsRealtimeDecoder(includesTimestamps: configuration.includeTimestamps, onTimedWords: configuration.onTimedWords)
        connection = RealtimeWebSocketConnection(provider: "ElevenLabs realtime", access: configuration.access,
                                                 decoder: decoder, pingInterval: .seconds(20))
    }

    public func connectTranscription() async throws -> AsyncThrowingStream<RealtimeTranscriptionEvent, Error> {
        let stream = try await connection.transcription(webSocketRequest())
        hasSentAudio = false
        return stream
    }

    public func sendAudioChunk(_ audioData: Data) async throws {
        guard !audioData.isEmpty else { return }

        try await connection.sendWhenReady(ElevenLabsRealtimeAPI.InputAudioChunk(
            audioBase64: audioData.base64EncodedString(),
            commit: false,
            sampleRate: sampleRate,
            previousText: hasSentAudio ? nil : configuration.languageContext
        ))
        hasSentAudio = true
    }

    public func requestCommit() async throws {
        try await connection.sendWhenReady(ElevenLabsRealtimeAPI.InputAudioChunk(
            audioBase64: "", commit: true, sampleRate: sampleRate, previousText: nil
        ))
    }

    public func disconnect() async {
        await connection.disconnect()
    }

    nonisolated func webSocketRequest() throws -> URLRequest {
        var queryItems = [
            URLQueryItem(name: "model_id", value: "scribe_v2_realtime"),
            URLQueryItem(name: "include_timestamps", value: configuration.includeTimestamps ? "true" : "false"),
            URLQueryItem(name: "audio_format", value: "pcm_\(sampleRate)"),
            URLQueryItem(name: "commit_strategy", value: configuration.commitStrategy.rawValue),
            URLQueryItem(name: "vad_silence_threshold_secs", value: String(configuration.vadSilenceThreshold / .seconds(1))),
            URLQueryItem(name: "vad_threshold", value: "0.4"),
            URLQueryItem(name: "min_speech_duration_ms", value: "100"),
            URLQueryItem(name: "min_silence_duration_ms", value: "100"),
            URLQueryItem(name: "enable_logging", value: "true"),
        ]
        if let language = configuration.pinnedLanguage {
            queryItems.append(URLQueryItem(name: "language_code", value: language))
        }
        queryItems += configuration.keyterms.map { URLQueryItem(name: "keyterms", value: $0) }

        return try configuration.access.webSocketRequest(upstream: Self.endpoint.appending(queryItems: queryItems))
    }
}
