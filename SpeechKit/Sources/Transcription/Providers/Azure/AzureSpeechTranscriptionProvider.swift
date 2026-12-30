import Foundation
import Synchronization

public struct AzureSpeechTranscriptionProvider: ProgressiveTranscriptionProvider {
    public let id = "azure-speech"
    public var maximumAudioByteCount: Int { AzureSpeechAPI.maximumAudioBytes }
    public var progressiveSampleRate: Int { AzureSpeechAPI.sampleRate }
    private let configuration: AzureSpeechProviderConfiguration
    private let session: URLSession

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
        let observer = AzureSpeechUploadObserver(bodyBytes: body.count, transport: configuration.access.transport,
                                                 completed: uploadFinished, responseTimeout: responseTimeout)
        defer { observer.stop() }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest, delegate: observer)
        } catch {
            throw observer.failure ?? error
        }
        guard let response = response as? HTTPURLResponse else { throw SpeechKitError.invalidResponse }
        return (data, response)
    }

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

    private static func multipart(_ definition: AzureSpeechAPI.Definition) throws -> MultipartFormDataBuilder {
        var multipart = MultipartFormDataBuilder()
        multipart.addField(name: "definition", value: String(decoding: try JSONEncoder().encode(definition), as: UTF8.self))
        return multipart
    }

    private func makeRequest(contentType: String) throws -> URLRequest {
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

    private func failure(for response: HTTPURLResponse) -> SpeechKitError {
        // Service messages can contain request text; keep diagnostics content-free.
        configuration.access.failure(response, body: HTTPURLResponse.localizedString(forStatusCode: response.statusCode))
    }

    private func decode(_ data: Data, response: HTTPURLResponse, warnings: [String]) throws -> TranscriptionResult {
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

final class AzureSpeechUploadObserver: NSObject, URLSessionTaskDelegate, Sendable {
    private let started = ContinuousClock.now
    private let completed: (@Sendable (Duration) -> Void)?
    private let transport: SpeechRelayTransport?
    private let bodyBytes: Int
    private let stallTimeout: Duration
    private let responseTimeout: Duration
    private let progress = Mutex<SpeechUploadWatchdog?>(nil)

    init(bodyBytes: Int, transport: SpeechRelayTransport?, completed: (@Sendable (Duration) -> Void)?,
         stallTimeout: Duration = .seconds(8), responseTimeout: Duration = .seconds(30)) {
        self.bodyBytes = bodyBytes
        self.transport = transport
        self.completed = completed
        self.stallTimeout = stallTimeout
        self.responseTimeout = responseTimeout
    }

    var failure: (any Error)? { progress.withLock { $0 }?.failure }

    func stop() {
        let watchdog = progress.withLock { progress in
            let watchdog = progress
            progress = nil
            return watchdog
        }
        watchdog?.stop()
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let watchdog = SpeechUploadWatchdog(stallTimeout: stallTimeout, responseTimeout: responseTimeout) { _ in task.cancel() }
        watchdog.offer(bodyBytes)
        watchdog.finishBody()
        progress.withLock { $0 = watchdog }
        watchdog.start()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        progress.withLock { $0 }?.sent(totalBytesSent)
        if totalBytesSent >= bodyBytes, totalBytesSent - bytesSent < bodyBytes {
            completed?(started.duration(to: .now))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        transport?.answer(challenge) ?? (.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        SpeechUploadMetrics.log(task: task, metrics: metrics, transport: transport)
    }
}
