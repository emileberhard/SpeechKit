import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct AssemblyAIProviderConfiguration: Sendable {
    public let access: SpeechProviderAccess
    public let pollInterval: Duration

    public init(access: SpeechProviderAccess, pollInterval: Duration) throws {
        guard pollInterval > .zero else {
            throw SpeechKitError.invalidConfiguration("pollInterval must be positive")
        }

        self.access = access
        self.pollInterval = pollInterval
    }
}

public final class AssemblyAITranscriptionProvider: TranscriptionProvider {
    public let id = "assemblyai"
    public let maximumAudioByteCount = 2_200_000_000

    private let configuration: AssemblyAIProviderConfiguration
    private let session: URLSession
    private let baseURL = URL(string: "https://api.assemblyai.com/v2")!

    public init(configuration: AssemblyAIProviderConfiguration) {
        self.configuration = configuration
        session = SpeechKitURLSessionFactory.batchSession(for: configuration.access)
    }

    public func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        let uploadURL = try await uploadAudio(request.audio.data)
        let transcriptID = try await submitTranscription(uploadURL: uploadURL, request: request)
        let text = try await pollForCompletion(transcriptID: transcriptID)
        return TranscriptionResult(text: text, providerID: id)
    }

    /// Universal-3.5 Pro accepts up to 1,000 keyterms of at most 6 words each;
    /// drop entries the API would reject.
    private static func compatibleKeyterms(from vocabulary: [String]) -> [String] {
        Array(
            CustomVocabulary.normalized(vocabulary)
                .filter { $0.split(separator: " ").count <= 6 }
                .prefix(1_000)
        )
    }

    private func uploadAudio(_ data: Data) async throws -> String {
        var urlRequest = try configuration.access.request(upstream: baseURL.appending(path: "upload"))
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = data

        let (responseData, _) = try await configuration.access.send(urlRequest, over: session)
        let decoded = try JSONDecoder().decode(AssemblyAIAPI.UploadResponse.self, from: responseData)
        return decoded.upload_url
    }

    private func submitTranscription(uploadURL: String, request: TranscriptionRequest) async throws -> String {
        var urlRequest = try configuration.access.request(upstream: baseURL.appending(path: "transcript"))
        urlRequest.httpMethod = "POST"
        urlRequest.addValue("application/json", forHTTPHeaderField: "Content-Type")

        // Universal-3.5 Pro first; the explicit universal-2 entry makes the
        // API's routing for languages outside U3.5 Pro's supported set
        // explicit instead of silent. word_boost is intentionally absent:
        // it silently downgrades U3.5 Pro requests to Universal-2.
        let keyterms = Self.compatibleKeyterms(from: request.customVocabulary)
        let singleLanguage = request.languageHints.count == 1 ? request.languageHints[0] : nil
        let body = AssemblyAIAPI.TranscriptRequest(
            audio_url: uploadURL,
            speech_models: ["universal-3-5-pro", "universal-2"],
            language_code: singleLanguage,
            language_detection: singleLanguage == nil ? true : nil,
            language_detection_options: singleLanguage == nil && !request.languageHints.isEmpty
                ? .init(expected_languages: request.languageHints)
                : nil,
            keyterms_prompt: keyterms.isEmpty ? nil : keyterms
        )

        urlRequest.httpBody = try JSONEncoder().encode(body)

        let (data, _) = try await configuration.access.send(urlRequest, over: session)
        let decoded = try JSONDecoder().decode(AssemblyAIAPI.TranscriptResponse.self, from: data)
        return decoded.id
    }

    private func pollForCompletion(transcriptID: String) async throws -> String {
        var urlRequest = try configuration.access.request(upstream: baseURL.appending(path: "transcript/\(transcriptID)"))
        urlRequest.httpMethod = "GET"

        while true {
            let (data, _) = try await configuration.access.send(urlRequest, over: session)
            let decoded = try JSONDecoder().decode(AssemblyAIAPI.StatusResponse.self, from: data)

            switch decoded.status {
            case "completed":
                guard let text = decoded.text else {
                    throw SpeechKitError.invalidResponse
                }
                return text

            case "error":
                throw SpeechKitError.providerFailure(decoded.error ?? "AssemblyAI transcription failed")

            default:
                try await Task.sleep(for: configuration.pollInterval)
            }
        }
    }
}
