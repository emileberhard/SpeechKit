import Foundation

public enum AzureSpeechModel: Sendable, Equatable {
    case fast
    case llmSpeech
    case enhanced(String)

    public static let maiTranscribe25: Self = .enhanced("MAI-Transcribe-2.5")
    public static let maiTranscribe2: Self = .enhanced("MAI-Transcribe-2")
    public static let maiTranscribe15: Self = .enhanced("MAI-Transcribe-1.5")

    /// Observed on the live endpoints: MAI-2 returns HTTP 400 for 51+ context items; MAI-2.5 accepts 10,000.
    public var maximumVocabularyTerms: Int? {
        switch modelID?.lowercased() {
        case "mai-transcribe-2": 50
        case "mai-transcribe-2.5": 10_000
        default: nil
        }
    }

    var maximumVocabularyTermCharacters: Int? {
        switch modelID?.lowercased() {
        case "mai-transcribe-2", "mai-transcribe-2.5": 50
        default: nil
        }
    }

    var supportsSpeakerAttribution: Bool {
        self == .maiTranscribe2 || self == .maiTranscribe25
    }

    var modelID: String? {
        if case .enhanced(let id) = self { id } else { nil }
    }
}

public struct AzureSpeechModelOptions: Encodable, Sendable {
    public enum TranscriptionStyle: String, Encodable, Sendable {
        case verbatim
        case clean
    }

    public enum Timestamps: String, Encodable, Sendable {
        case none
        case segment
        case word
    }

    public let transcribeStyle: TranscriptionStyle?
    public let timestamps: Timestamps?

    public init(transcribeStyle: TranscriptionStyle? = nil, timestamps: Timestamps? = nil) {
        self.transcribeStyle = transcribeStyle
        self.timestamps = timestamps
    }
}

public enum AzureSpeechProfanityFilter: String, Encodable, Sendable {
    case none = "None"
    case masked = "Masked"
    case removed = "Removed"
    case tags = "Tags"
}

public struct AzureSpeechProviderConfiguration: Sendable {
    public let access: SpeechProviderAccess
    public let model: AzureSpeechModel
    public let apiVersion: String
    public let modelOptions: AzureSpeechModelOptions?
    public let profanityFilter: AzureSpeechProfanityFilter?

    public init(
        access: SpeechProviderAccess,
        model: AzureSpeechModel = .maiTranscribe2,
        apiVersion: String = "2025-10-15",
        modelOptions: AzureSpeechModelOptions? = nil,
        profanityFilter: AzureSpeechProfanityFilter? = nil
    ) throws {
        if let modelID = model.modelID, modelID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw SpeechKitError.invalidConfiguration("Azure Speech model ID is empty")
        }
        guard !apiVersion.isEmpty else {
            throw SpeechKitError.invalidConfiguration("Azure Speech API version is empty")
        }
        if modelOptions != nil, model.modelID == nil {
            throw SpeechKitError.invalidConfiguration("Model options require an enhanced Azure Speech model")
        }
        self.access = access
        self.model = model
        self.apiVersion = apiVersion
        self.modelOptions = modelOptions
        self.profanityFilter = profanityFilter
    }
}

enum AzureSpeechAPI {
    static let transcribePath = "/speechtotext/transcriptions:transcribe"
    static let sampleRate = 16_000
    static let maximumAudioBytes = 250_000_000 - 1

    struct Definition: Encodable {
        struct EnhancedMode: Encodable {
            let enabled = true
            let model: String?
            let task: String?
            let prompt: [String]?
            let modelOptions: AzureSpeechModelOptions?
        }
        struct PhraseList: Encodable { let phrases: [String] }
        struct Diarization: Encodable { let enabled = true }

        let enhancedMode: EnhancedMode?
        let phraseList: PhraseList?
        let locales: [String]?
        let diarization: Diarization?
        let profanityFilterMode: AzureSpeechProfanityFilter?
    }

    struct TranscriptionResponse: Decodable {
        struct Phrase: Decodable { let text: String }
        let combinedPhrases: [Phrase]
    }

    struct SpeakerResponse: Decodable {
        struct Phrase: Decodable {
            struct Word: Decodable {
                let offsetMilliseconds: Int64
                let durationMilliseconds: Int64
            }
            let speaker: Int
            let text: String
            let words: [Word]
        }
        let durationMilliseconds: Int64
        let combinedPhrases: [TranscriptionResponse.Phrase]
        let phrases: [Phrase]

        func validatedPhrases() throws -> [SpeakerPhrase] {
            guard durationMilliseconds >= 0,
                  normalized(combinedPhrases.map(\.text)) == normalized(phrases.map(\.text)) else {
                throw SpeechKitError.invalidResponse
            }
            guard !phrases.isEmpty else { return [] }
            guard durationMilliseconds > 0 else { throw SpeechKitError.invalidResponse }
            return try phrases.map { phrase in
                guard phrase.speaker >= 0, !phrase.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !phrase.words.isEmpty else { throw SpeechKitError.invalidResponse }
                var previous: Int64 = -1
                let words = try phrase.words.compactMap { word -> Range<Duration>? in
                    guard word.offsetMilliseconds >= 0, word.offsetMilliseconds >= previous,
                          word.durationMilliseconds > 0 else { throw SpeechKitError.invalidResponse }
                    previous = word.offsetMilliseconds
                    guard word.offsetMilliseconds < durationMilliseconds else { return nil }
                    let length = min(word.durationMilliseconds, durationMilliseconds - word.offsetMilliseconds)
                    return Duration.milliseconds(word.offsetMilliseconds)..<Duration.milliseconds(word.offsetMilliseconds + length)
                }
                return SpeakerPhrase(speaker: phrase.speaker, text: phrase.text, words: words)
            }
        }

        private func normalized(_ texts: [String]) -> String {
            texts.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }

    static func speakerDefinition(
        configuration: AzureSpeechProviderConfiguration,
        request: ProgressiveTranscriptionRequest
    ) throws -> (Definition, warnings: [String]) {
        guard configuration.model.supportsSpeakerAttribution else {
            throw SpeechKitError.invalidConfiguration("Speaker-attributed transcription requires MAI-Transcribe-2 or 2.5")
        }
        let (plain, warnings) = try definition(configuration: configuration, request: request)
        return (Definition(
            enhancedMode: .init(model: configuration.model.modelID, task: nil, prompt: nil,
                                modelOptions: .init(transcribeStyle: configuration.modelOptions?.transcribeStyle, timestamps: .word)),
            phraseList: plain.phraseList, locales: plain.locales, diarization: .init(),
            profanityFilterMode: plain.profanityFilterMode
        ), warnings)
    }

    static func definition(
        configuration: AzureSpeechProviderConfiguration,
        request: ProgressiveTranscriptionRequest
    ) throws -> (Definition, warnings: [String]) {
        let instructions = request.instructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let instructions, !instructions.isEmpty {
            guard configuration.model == .llmSpeech else {
                throw SpeechKitError.invalidRequest("This Azure Speech model does not support custom instructions")
            }
            guard instructions.count <= 20_000 else {
                throw SpeechKitError.invalidRequest("Azure LLM Speech instructions exceed 20,000 characters")
            }
        }
        let enhanced: Definition.EnhancedMode?
        switch configuration.model {
        case .fast:
            enhanced = nil
        case .llmSpeech:
            enhanced = .init(
                model: nil, task: "transcribe",
                prompt: instructions.flatMap { $0.isEmpty ? nil : [$0] }, modelOptions: nil
            )
        case .enhanced(let model):
            enhanced = .init(model: model, task: nil, prompt: nil, modelOptions: configuration.modelOptions)
        }
        let hints = CustomVocabulary.normalized(request.languageHints)
        let supportsMultipleHints = configuration.model == .fast
        let ignoredHints = hints.count > 1 && !supportsMultipleHints
        var warnings = ignoredHints
            ? ["This Azure Speech model uses automatic language detection when multiple language hints are supplied."]
            : []
        var phrases = CustomVocabulary.normalized(request.customVocabulary)
        if let limit = configuration.model.maximumVocabularyTermCharacters {
            let compatible = phrases.filter { $0.unicodeScalars.count <= limit }
            if compatible.count != phrases.count {
                warnings.append("This Azure Speech model accepts dictionary terms up to \(limit) characters; omitted \(phrases.count - compatible.count) longer terms. The supplied dictionary was not changed.")
            }
            phrases = compatible
        }
        if let limit = configuration.model.maximumVocabularyTerms, phrases.count > limit {
            warnings.append("This Azure Speech model accepts \(limit) dictionary terms; sent the first \(limit) of \(phrases.count). The supplied dictionary was not changed.")
            phrases = Array(phrases.prefix(limit))
        }
        return (
            Definition(
                enhancedMode: enhanced,
                phraseList: phrases.isEmpty ? nil : .init(phrases: phrases),
                locales: hints.isEmpty || ignoredHints ? nil : hints,
                diarization: nil,
                profanityFilterMode: configuration.profanityFilter
            ),
            warnings
        )
    }
}
