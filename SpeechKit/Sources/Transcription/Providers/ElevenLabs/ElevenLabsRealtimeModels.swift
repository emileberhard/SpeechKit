import Foundation

public enum ElevenLabsRealtimeCommitStrategy: String, Sendable {
    case manual
    case vad
}

public struct ElevenLabsRealtimeSessionConfiguration: Sendable {
    private static let previousTextRecommendedLimit = 50

    public let access: SpeechProviderAccess
    public let keyterms: [String]
    /// Ordered ISO 639-1 language codes expected during the session. A single
    /// language is pinned through `language_code`; several languages keep
    /// automatic detection enabled and prime the first audio chunk through
    /// `previous_text`.
    public let languageHints: [String]
    public let sampleRate: Int
    public let includeTimestamps: Bool
    public let commitStrategy: ElevenLabsRealtimeCommitStrategy
    public let vadSilenceThreshold: Duration
    let onTimedWords: (@Sendable ([TimedTranscript.Word]) -> Void)?

    public init(
        access: SpeechProviderAccess,
        keyterms: [String] = [],
        languageHints: [String] = [],
        sampleRate: Int = 16_000,
        includeTimestamps: Bool = true,
        commitStrategy: ElevenLabsRealtimeCommitStrategy = .vad,
        vadSilenceThreshold: Duration = .seconds(3),
        onTimedWords: (@Sendable ([TimedTranscript.Word]) -> Void)? = nil
    ) throws {
        guard sampleRate > 0 else {
            throw SpeechKitError.invalidConfiguration("ElevenLabs realtime sample rate must be > 0")
        }
        guard vadSilenceThreshold > .zero else {
            throw SpeechKitError.invalidConfiguration("ElevenLabs realtime vadSilenceThreshold must be positive")
        }
        self.vadSilenceThreshold = vadSilenceThreshold
        self.onTimedWords = onTimedWords
        self.sampleRate = sampleRate
        self.access = access
        self.keyterms = try Self.keytermLimits.validated(keyterms)
        self.languageHints = distinctBaseLanguageCodes(from: languageHints)
        self.includeTimestamps = includeTimestamps || onTimedWords != nil
        self.commitStrategy = commitStrategy
    }

    private static let keytermLimits = RealtimeKeytermLimits(provider: "ElevenLabs", count: 50, characters: 20)

    public static func compatibleKeyterms(from vocabulary: [String]) -> [String] {
        keytermLimits.compatible(from: vocabulary)
    }

    var pinnedLanguage: String? {
        languageHints.count == 1 ? languageHints[0] : nil
    }

    var languageContext: String? {
        guard languageHints.count > 1 else { return nil }

        let names = languageHints.map { Locale(identifier: $0).localizedString(forLanguageCode: $0) ?? $0 }
        for languages in [names, languageHints] {
            let sentence = "Vi pratar \(languages.dropLast().joined(separator: ", ")) and \(languages.last!)."
            if sentence.count < Self.previousTextRecommendedLimit { return sentence }
        }

        var codes = languageHints
        while codes.joined(separator: "/").count >= Self.previousTextRecommendedLimit { codes.removeLast() }
        return codes.joined(separator: "/")
    }
}

enum ElevenLabsRealtimeAPI {
    struct InputAudioChunk: Encodable {
        // The production socket and ElevenLabs' current JavaScript SDK commit
        // with an empty audio chunk. The standalone `message_type: commit`
        // shown in one docs surface is rejected by the live VAD endpoint.
        let messageType = "input_audio_chunk"
        let audioBase64: String
        let commit: Bool
        let sampleRate: Int
        let previousText: String?

        enum CodingKeys: String, CodingKey {
            case messageType = "message_type"
            case audioBase64 = "audio_base_64"
            case commit
            case sampleRate = "sample_rate"
            case previousText = "previous_text"
        }
    }
}

struct ElevenLabsRealtimeDecoder: RealtimeEventDecoder {
    private struct Message: Decodable {
        let message_type: String
        let text: String?
        let error: String?
        let message: String?
        let words: [ElevenLabsTranscriptionProvider.TimedResponse.Token]?
    }

    let includesTimestamps: Bool
    var onTimedWords: (@Sendable ([TimedTranscript.Word]) -> Void)?

    func decode(_ message: Data) throws -> [RealtimeServerEvent] {
        let message = try JSONDecoder().decode(Message.self, from: message)

        switch message.message_type {
        case "session_started":
            return [.ready]
        case "partial_transcript", "final_transcript", "final_transcript_with_timestamps":
            return []
        case "committed_transcript":
            guard let text = message.text else { throw SpeechKitError.invalidResponse }
            let commit = RealtimeServerEvent.transcription(.committedTranscript(text))
            return includesTimestamps ? [commit] : [commit, .transcription(.finalizationCompleted)]
        case "committed_transcript_with_timestamps":
            onTimedWords?(message.words?.compactMap(\.word) ?? [])
            return [.transcription(.finalizationCompleted)]
        default:
            let details = message.error ?? message.message ?? "Unknown error"
            throw RealtimeSessionError.server(message: "ElevenLabs realtime \(message.message_type): \(details)")
        }
    }
}
