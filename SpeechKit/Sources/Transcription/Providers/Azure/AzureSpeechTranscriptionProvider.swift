import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct AzureSpeechTranscriptionProvider: TranscriptionProvider {
    public let id = "azure-speech"
    public var maximumAudioByteCount: Int { AzureSpeechAPI.maximumAudioBytes }
    let configuration: AzureSpeechProviderConfiguration
    let session: URLSession

    public init(configuration: AzureSpeechProviderConfiguration) {
        self.configuration = configuration
        session = SpeechKitURLSessionFactory.batchSession(for: configuration.access)
    }

    @concurrent public func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        let (definition, warnings) = try AzureSpeechAPI.definition(configuration: configuration, request: .init(
            languageHints: request.languageHints,
            customVocabulary: request.customVocabulary,
            instructions: request.instructions
        ))
        let (data, response) = try await upload(request.audio, multipart: Self.multipart(definition), uploadFinished: nil)
        return try decode(data, response: response, warnings: warnings)
    }

    @concurrent public func transcribeSpeakers(_ request: TranscriptionRequest,
        uploadFinished: (@Sendable (Duration) -> Void)? = nil) async throws -> [SpeakerPhrase] {
        let (definition, _) = try AzureSpeechAPI.speakerDefinition(configuration: configuration, request: .init(
            languageHints: request.languageHints, customVocabulary: request.customVocabulary, instructions: request.instructions
        ))
        let (data, response) = try await upload(request.audio, multipart: Self.multipart(definition), uploadFinished: uploadFinished)
        guard (200..<300).contains(response.statusCode) else { throw failure(for: response) }
        return try JSONDecoder().decode(AzureSpeechAPI.SpeakerResponse.self, from: data).validatedPhrases()
    }

    @concurrent public func transcribeTimed(_ request: TranscriptionRequest) async throws -> TimedTranscript {
        let (definition, warnings) = try AzureSpeechAPI.speakerDefinition(configuration: configuration, request: .init(
            languageHints: request.languageHints, customVocabulary: request.customVocabulary, instructions: request.instructions
        ))
        let form = try Self.multipart(definition)
        let (data, response) = try await FileTranscription.send {
            try await upload(request.audio, multipart: form, uploadFinished: nil, responseTimeout: FileTranscription.responseTimeout)
        }
        let result = try decode(data, response: response, warnings: warnings)
        return TimedTranscript(result: result, turns: try JSONDecoder().decode(AzureSpeechAPI.TimedResponse.self, from: data).turns)
    }

    private func upload(_ audio: TranscriptionAudio, multipart form: MultipartFormDataBuilder,
                        uploadFinished: (@Sendable (Duration) -> Void)?, responseTimeout: Duration = .seconds(30))
        async throws -> (Data, HTTPURLResponse) {
        let fileExtension = audio.fileExtension.lowercased()
        guard ["wav", "mp3", "flac"].contains(fileExtension),
              audio.data.count <= AzureSpeechAPI.maximumAudioBytes else {
            throw SpeechKitError.invalidRequest("Azure Speech audio must be WAV, MP3, or FLAC smaller than 250 MB")
        }
        var multipart = form
        multipart.addFile(
            name: "audio", fileName: "recording.\(fileExtension)",
            mimeType: fileExtension == "mp3" ? "audio/mpeg" : "audio/\(fileExtension)",
            data: audio.data
        )
        var urlRequest = try makeRequest(contentType: multipart.contentType)
        let body = multipart.finish()
        urlRequest.httpBody = body
        urlRequest.timeoutInterval = max(urlRequest.timeoutInterval, responseTimeout / .seconds(1))
        let (data, response) = try await session.upload(urlRequest, bodyBytes: body.count,
                                                        transport: configuration.access.transport, responseTimeout: responseTimeout,
                                                        finished: uploadFinished)
        guard let response = response as? HTTPURLResponse else { throw SpeechKitError.invalidResponse }
        return (data, response)
    }

    static func multipart(_ definition: AzureSpeechAPI.Definition) throws -> MultipartFormDataBuilder {
        var multipart = MultipartFormDataBuilder()
        multipart.addField(name: "definition", value: String(decoding: try JSONEncoder().encode(definition), as: UTF8.self))
        return multipart
    }

    func makeRequest(contentType: String) throws -> URLRequest {
        var query = URLComponents()
        query.queryItems = [.init(name: "api-version", value: configuration.apiVersion)]
        var request = try configuration.access.azureSpeechRelay().request(
            percentEncodedPath: AzureSpeechAPI.transcribePath,
            percentEncodedQuery: query.percentEncodedQuery,
            webSocket: false
        )
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        return request
    }

    func failure(for response: HTTPURLResponse) -> SpeechKitError {
        // Service messages can contain request text; keep diagnostics content-free.
        configuration.access.failure(response, body: HTTPURLResponse.localizedString(forStatusCode: response.statusCode))
    }

    func decode(_ data: Data, response: HTTPURLResponse, warnings: [String]) throws -> TranscriptionResult {
        guard (200..<300).contains(response.statusCode) else {
            throw failure(for: response)
        }
        let decoded = try JSONDecoder().decode(AzureSpeechAPI.TranscriptionResponse.self, from: data)
        return TranscriptionResult(
            text: decoded.combinedPhrases.map(\.text).joined(separator: "\n"),
            providerID: id,
            modelID: configuration.model.rawValue,
            warnings: warnings
        )
    }
}
