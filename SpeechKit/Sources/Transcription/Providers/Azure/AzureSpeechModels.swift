import Foundation

public enum AzureSpeechModel: String, Encodable, Sendable {
    case maiTranscribe25 = "MAI-Transcribe-2.5"
    case maiTranscribe2 = "MAI-Transcribe-2"

    static let maximumVocabularyTermCharacters = 50

    /// Observed on the live endpoints: MAI-2 returns HTTP 400 for 51+ context items; MAI-2.5 accepts 10,000.
    var maximumVocabularyTerms: Int {
        switch self {
        case .maiTranscribe2: 50
        case .maiTranscribe25: 10_000
        }
    }
}

public struct AzureSpeechModelOptions: Encodable, Sendable {
    public enum TranscriptionStyle: String, Encodable, Sendable {
        case verbatim
        case clean
    }

    enum Timestamps: String, Encodable {
        case word
    }

    public let transcribeStyle: TranscriptionStyle?
    var timestamps: Timestamps?

    public init(transcribeStyle: TranscriptionStyle? = nil) {
        self.transcribeStyle = transcribeStyle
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
        guard !apiVersion.isEmpty else {
            throw SpeechKitError.invalidConfiguration("Azure Speech API version is empty")
        }
        self.apiVersion = apiVersion
        self.access = access
        self.model = model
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
            let model: AzureSpeechModel
            var modelOptions: AzureSpeechModelOptions?
        }
        struct PhraseList: Encodable { let phrases: [String] }
        struct Diarization: Encodable { let enabled = true }

        var enhancedMode: EnhancedMode
        let phraseList: PhraseList?
        let locales: [String]?
        var diarization: Diarization?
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

    struct TimedResponse: Decodable {
        struct Phrase: Decodable {
            struct Word: Decodable {
                let text: String
                let offsetMilliseconds: Int64
                let durationMilliseconds: Int64
            }
            let speaker: Int?
            let text: String
            let offsetMilliseconds: Int64
            let durationMilliseconds: Int64
            let words: [Word]?
        }
        let phrases: [Phrase]

        var turns: [TimedTranscript.Turn] {
            phrases.map { phrase in
                TimedTranscript.Turn(
                    speaker: phrase.speaker,
                    range: Self.range(phrase.offsetMilliseconds, phrase.durationMilliseconds),
                    text: phrase.text,
                    words: (phrase.words ?? []).map {
                        TimedTranscript.Word(text: $0.text, range: Self.range($0.offsetMilliseconds, $0.durationMilliseconds))
                    }
                )
            }
        }

        private static func range(_ offset: Int64, _ duration: Int64) -> Range<Duration> {
            let start = Duration.milliseconds(offset)
            return start..<start + .milliseconds(max(0, duration))
        }
    }

    static func speakerDefinition(
        configuration: AzureSpeechProviderConfiguration,
        request: ProgressiveTranscriptionRequest
    ) throws -> (Definition, warnings: [String]) {
        let (plain, warnings) = try definition(configuration: configuration, request: request)
        var definition = plain
        var modelOptions = configuration.modelOptions ?? .init()
        modelOptions.timestamps = .word
        definition.enhancedMode.modelOptions = modelOptions
        definition.diarization = .init()
        return (definition, warnings)
    }

    static func definition(
        configuration: AzureSpeechProviderConfiguration,
        request: ProgressiveTranscriptionRequest
    ) throws -> (Definition, warnings: [String]) {
        let instructions = request.instructions?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let instructions, !instructions.isEmpty {
            throw SpeechKitError.invalidRequest("This Azure Speech model does not support custom instructions")
        }
        let hints = CustomVocabulary.normalized(request.languageHints)
        var warnings = hints.count > 1
            ? ["This Azure Speech model uses automatic language detection when multiple language hints are supplied."]
            : []
        let vocabulary = CustomVocabulary.normalized(request.customVocabulary)
        let characterLimit = AzureSpeechModel.maximumVocabularyTermCharacters
        var phrases = vocabulary.filter { $0.unicodeScalars.count <= characterLimit }
        if phrases.count != vocabulary.count {
            warnings.append("This Azure Speech model accepts dictionary terms up to \(characterLimit) characters; omitted \(vocabulary.count - phrases.count) longer terms. The supplied dictionary was not changed.")
        }
        let termLimit = configuration.model.maximumVocabularyTerms
        if phrases.count > termLimit {
            warnings.append("This Azure Speech model accepts \(termLimit) dictionary terms; sent the first \(termLimit) of \(phrases.count). The supplied dictionary was not changed.")
            phrases = Array(phrases.prefix(termLimit))
        }
        return (
            Definition(
                enhancedMode: .init(model: configuration.model, modelOptions: configuration.modelOptions),
                phraseList: phrases.isEmpty ? nil : .init(phrases: phrases),
                locales: hints.count == 1 ? hints : nil,
                diarization: nil,
                profanityFilterMode: configuration.profanityFilter
            ),
            warnings
        )
    }
}
