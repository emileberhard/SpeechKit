import Foundation

public struct ElevenLabsProviderConfiguration: Sendable {
    public let access: SpeechProviderAccess

    public init(access: SpeechProviderAccess) {
        self.access = access
    }
}

public final class ElevenLabsTranscriptionProvider: TranscriptionProvider {
    public let id = "elevenlabs"
    public let maximumAudioByteCount = 3_000_000_000

    private let configuration: ElevenLabsProviderConfiguration
    private let session: URLSession
    private let batchEndpoint = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!

    public init(configuration: ElevenLabsProviderConfiguration) {
        self.configuration = configuration
        session = SpeechKitURLSessionFactory.batchSession(for: configuration.access)
    }

    @concurrent public func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        let boundary = UUID().uuidString

        var multipart = MultipartFormDataBuilder(boundary: boundary)
        multipart.addFile(
            name: "file",
            fileName: request.audio.fileName,
            mimeType: request.audio.mimeType,
            data: request.audio.data
        )
        multipart.addField(name: "model_id", value: "scribe_v2")

        if request.languageHints.count == 1 {
            multipart.addField(name: "language_code", value: request.languageHints[0])
        }

        let keyterms = Self.compatibleKeyterms(from: request.customVocabulary)
        for keyterm in keyterms {
            multipart.addField(name: "keyterms", value: keyterm)
        }

        multipart.finalize()

        var urlRequest = try configuration.access.request(upstream: batchEndpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.addValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = multipart.build()

        let (data, _) = try await configuration.access.response(to: urlRequest, on: session)
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        return TranscriptionResult(text: decoded.text, providerID: id)
    }

    private struct Response: Decodable {
        let text: String
    }

    /// Scribe v2 accepts up to 1,000 keyterms of at most 50 characters and
    /// 5 words each; drop entries the API would reject.
    private static func compatibleKeyterms(from vocabulary: [String]) -> [String] {
        Array(
            CustomVocabulary.normalized(vocabulary)
                .filter {
                    $0.count <= 50
                        && $0.split(whereSeparator: { $0.isWhitespace }).count <= 5
                }
                .prefix(1_000)
        )
    }
}
