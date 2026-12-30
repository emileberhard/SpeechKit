import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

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
    private static let model = "scribe_v2"
    private let batchEndpoint = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!

    public init(configuration: ElevenLabsProviderConfiguration) {
        self.configuration = configuration
        session = SpeechKitURLSessionFactory.batchSession(for: configuration.access)
    }

    @concurrent public func transcribe(_ request: TranscriptionRequest) async throws -> TranscriptionResult {
        let (data, _) = try await configuration.access.send(urlRequest(for: request), over: session)
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        return TranscriptionResult(text: decoded.text, providerID: id)
    }

    @concurrent public func transcribeTimed(_ request: TranscriptionRequest) async throws -> TimedTranscript {
        var urlRequest = try urlRequest(for: request, options: ["diarize": "true", "tag_audio_events": "false"])
        urlRequest.timeoutInterval = FileTranscription.responseTimeout / .seconds(1)
        let (data, response) = try await FileTranscription.send {
            try await configuration.access.reply(to: urlRequest, over: session)
        }
        try configuration.access.requireSuccess(data, response)
        let decoded = try JSONDecoder().decode(TimedResponse.self, from: data)
        return TimedTranscript(
            result: TranscriptionResult(text: decoded.text, providerID: id, modelID: Self.model, languageCode: decoded.languageCode),
            turns: decoded.turns
        )
    }

    private func urlRequest(for request: TranscriptionRequest, options: KeyValuePairs<String, String> = [:]) throws -> URLRequest {
        var multipart = MultipartFormDataBuilder()
        multipart.addFile(
            name: "file",
            fileName: request.audio.fileName,
            mimeType: request.audio.mimeType,
            data: request.audio.data
        )
        multipart.addField(name: "model_id", value: Self.model)

        if request.languageHints.count == 1 {
            multipart.addField(name: "language_code", value: request.languageHints[0])
        }

        let keyterms = Self.compatibleKeyterms(from: request.customVocabulary)
        multipart.addArrayField(name: "keyterms", values: keyterms)
        for (name, value) in options {
            multipart.addField(name: name, value: value)
        }

        var urlRequest = try configuration.access.request(upstream: batchEndpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.addValue(multipart.contentType, forHTTPHeaderField: "Content-Type")
        urlRequest.httpBody = multipart.finish()
        return urlRequest
    }

    private struct Response: Decodable {
        let text: String
    }

    struct TimedResponse: Decodable {
        struct Token: Decodable {
            let text: String
            let start: Double?
            let end: Double?
            let type: String
            let speaker: String?

            enum CodingKeys: String, CodingKey {
                case text, start, end, type
                case speaker = "speaker_id"
            }

            var word: TimedTranscript.Word? {
                guard type != "spacing", let start, let end, start <= end else { return nil }
                return TimedTranscript.Word(text: text, range: .milliseconds(start * 1_000)..<Duration.milliseconds(end * 1_000))
            }
        }

        let text: String
        let languageCode: String?
        let words: [Token]

        enum CodingKeys: String, CodingKey {
            case text, words
            case languageCode = "language_code"
        }

        var turns: [TimedTranscript.Turn] {
            var speakers: [String] = []
            var groups: [(speaker: Int?, tokens: [Token])] = []
            for token in words {
                if token.type == "spacing", !groups.isEmpty {
                    groups[groups.count - 1].tokens.append(token)
                    continue
                }
                let speaker = token.speaker.map { name in
                    speakers.firstIndex(of: name) ?? {
                        speakers.append(name)
                        return speakers.count - 1
                    }()
                }
                if let last = groups.last, last.speaker == speaker {
                    groups[groups.count - 1].tokens.append(token)
                } else {
                    groups.append((speaker, [token]))
                }
            }
            return groups.compactMap { group in
                let words = group.tokens.compactMap(\.word)
                guard let first = words.first, let end = words.map(\.range.upperBound).max() else { return nil }
                return TimedTranscript.Turn(
                    speaker: group.speaker,
                    range: first.range.lowerBound..<max(first.range.lowerBound, end),
                    text: group.tokens.map(\.text).joined().trimmingCharacters(in: .whitespacesAndNewlines),
                    words: words
                )
            }
        }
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
