import Foundation

public struct GeminiRealtimeSessionConfiguration: Sendable {
    public let access: SpeechProviderAccess
    public let customVocabulary: [String]
    public let languageHints: [String]
    public let mode: GeminiTranscriptionMode

    public init(
        access: SpeechProviderAccess,
        customVocabulary: [String] = [],
        languageHints: [String] = [],
        mode: GeminiTranscriptionMode = .verbatim
    ) {
        self.access = access
        self.customVocabulary = GeminiTranscribeAPI.customVocabulary(from: customVocabulary)
        self.languageHints = languageHints
        self.mode = mode
    }
}

enum GeminiRealtimeAPI {
    struct Setup: Encodable {
        struct Configuration: Encodable {
            struct GenerationConfiguration: Encodable {
                let responseModalities = ["TEXT"]
            }

            struct RealtimeInputConfiguration: Encodable {
                struct AutomaticActivityDetection: Encodable {
                    let disabled = true
                }

                let automaticActivityDetection = AutomaticActivityDetection()
            }

            struct AudioTranscriptionConfiguration: Encodable {
                let languageCodes: [String]
                let customVocabulary: [String]
                let mode: String
            }

            let model = "models/gemini-3.5-transcribe-live"
            let generationConfig = GenerationConfiguration()
            let realtimeInputConfig = RealtimeInputConfiguration()
            let inputAudioTranscription: AudioTranscriptionConfiguration
        }

        let setup: Configuration

        init(configuration: GeminiRealtimeSessionConfiguration) {
            setup = Configuration(inputAudioTranscription: .init(
                languageCodes: GeminiTranscribeAPI.languageCodes(from: configuration.languageHints),
                customVocabulary: configuration.customVocabulary,
                mode: configuration.mode.rawValue.uppercased()
            ))
        }
    }

    enum Input: Encodable {
        case activityStart
        case audio(data: Data, mimeType: String)
        case activityEnd
    }

    struct InputPayload: Encodable {
        let realtimeInput: Input
    }
}

struct GeminiRealtimeDecoder: RealtimeEventDecoder {
    private struct Message: Decodable {
        struct SetupComplete: Decodable {}

        struct ServerContent: Decodable {
            struct Transcription: Decodable {
                let text: String
            }

            let inputTranscription: Transcription?
        }

        struct ProviderError: Decodable {
            let code: Int?
            let message: String?
            let status: String?
        }

        let setupComplete: SetupComplete?
        let serverContent: ServerContent?
        let error: ProviderError?
    }

    func decode(_ message: Data) throws -> [RealtimeServerEvent] {
        let message = try JSONDecoder().decode(Message.self, from: message)

        if let error = message.error {
            let details = [error.status, error.message, error.code.map(String.init)].compactMap { $0 }.joined(separator: ": ")
            throw RealtimeSessionError.server(message: "Gemini realtime error: \(details.isEmpty ? "Unknown error" : details)")
        }
        if message.setupComplete != nil { return [.ready] }
        if let transcript = message.serverContent?.inputTranscription?.text {
            return [.transcription(.committedTranscript(transcript)), .transcription(.finalizationCompleted)]
        }
        return []
    }
}
