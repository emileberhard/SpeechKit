import Foundation

extension AzureSpeechTranscriptionProvider: ProgressiveTranscriptionProvider {
    public var progressiveSampleRate: Int { AzureSpeechAPI.sampleRate }

    public func startProgressiveTranscription(
        _ request: ProgressiveTranscriptionRequest
    ) async throws -> ProgressiveTranscriptionSession {
        let (definition, warnings) = try AzureSpeechAPI.definition(configuration: configuration, request: request)
        let multipart = try Self.multipart(definition)
        var framing = multipart.streamingFile(name: "audio", fileName: "recording.wav", mimeType: "audio/wav")
        framing.prefix.append(try PCM16WAVFile.streamingHeader(sampleRate: AzureSpeechAPI.sampleRate))
        let urlRequest = try makeRequest(contentType: multipart.contentType)
        try Task.checkCancellation()
        return try ProgressiveTranscriptionSession(
            sampleRate: AzureSpeechAPI.sampleRate,
            maximumAudioBytes: AzureSpeechAPI.maximumAudioBytes - PCM16WAVFile.headerByteCount,
            request: urlRequest,
            bodyPrefix: framing.prefix,
            bodySuffix: framing.suffix,
            sessionConfiguration: session.configuration,
            transport: configuration.access.transport,
            failure: { failure(for: $0) },
            decode: { data, response in
                try decode(data, response: response, warnings: warnings)
            }
        )
    }
}
