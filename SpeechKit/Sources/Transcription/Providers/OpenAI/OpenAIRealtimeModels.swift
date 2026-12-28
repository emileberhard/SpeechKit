import Foundation

public enum OpenAIRealtimeTranscriptionDelay: String, Sendable, Encodable {
    case minimal
    case low
    case medium
    case high
    case xhigh
}

public enum OpenAIRealtimeNoiseReduction: String, Sendable, Encodable {
    case nearField = "near_field"
    case farField = "far_field"
}

public enum OpenAIRealtimeSemanticVADEagerness: String, Sendable, Encodable {
    case low
    case medium
    case high
    case auto
}

public enum OpenAIRealtimeTurnDetection: Sendable, Equatable {
    case disabled
    case semanticVAD(eagerness: OpenAIRealtimeSemanticVADEagerness)
}

public struct OpenAIRealtimeSessionConfiguration: Sendable {
    public let access: SpeechProviderAccess
    public let modelID: String
    public let customVocabulary: [String]
    /// Expected languages (ISO 639-1). The realtime API only accepts a single
    /// `language` per session: one hint pins it, while several expected
    /// languages can only travel in the transcription prompt — and only the
    /// gpt-4o transcribe family treats the prompt as free-form instructions.
    public let languageHints: [String]
    public let turnDetection: OpenAIRealtimeTurnDetection
    public let transcriptionDelay: OpenAIRealtimeTranscriptionDelay?
    public let noiseReduction: OpenAIRealtimeNoiseReduction?

    public init(
        access: SpeechProviderAccess,
        modelID: String = "gpt-realtime-whisper",
        customVocabulary: [String] = [],
        languageHints: [String] = [],
        turnDetection: OpenAIRealtimeTurnDetection = .disabled,
        transcriptionDelay: OpenAIRealtimeTranscriptionDelay? = nil,
        noiseReduction: OpenAIRealtimeNoiseReduction? = nil
    ) throws {
        guard !modelID.isEmpty else {
            throw SpeechKitError.invalidConfiguration("OpenAI realtime transcription model is required")
        }
        if Self.isRealtimeWhisper(modelID) {
            guard turnDetection == .disabled else {
                throw SpeechKitError.invalidConfiguration(
                    "gpt-realtime-whisper requires OpenAI turn detection to be disabled"
                )
            }
        } else if transcriptionDelay != nil {
            throw SpeechKitError.invalidConfiguration(
                "OpenAI realtime transcription delay is only supported by gpt-realtime-whisper"
            )
        }

        self.access = access
        self.modelID = modelID
        self.customVocabulary = CustomVocabulary.normalized(customVocabulary)
        self.languageHints = languageHints
        self.turnDetection = turnDetection
        self.transcriptionDelay = transcriptionDelay
        self.noiseReduction = noiseReduction
    }

    public static func supportsCustomVocabulary(modelID: String) -> Bool {
        !isRealtimeWhisper(modelID)
    }

    private static func isRealtimeWhisper(_ modelID: String) -> Bool {
        modelID.hasPrefix("gpt-realtime-whisper")
    }

    var transcriptionPrompt: String? {
        var sections: [String] = []
        var length = 0
        func appendSection(title: String, values: [String], separator: String) {
            let sectionSeparator = sections.isEmpty ? 0 : 2
            var section = title
            var hasValue = false
            for value in values {
                let addition = (hasValue ? separator : "") + value
                guard length + sectionSeparator + section.unicodeScalars.count + addition.unicodeScalars.count <= 1_024 else { continue }
                section += addition
                hasValue = true
            }
            guard hasValue else { return }
            sections.append(section)
            length += sectionSeparator + section.unicodeScalars.count
        }

        if languageHints.count > 1, modelID.hasPrefix("gpt-4o-") {
            appendSection(title: "# Expected Languages\n", values: languageHints, separator: ", ")
        }
        if Self.supportsCustomVocabulary(modelID: modelID) {
            appendSection(title: "# Dictionary / Common Words\n- ", values: customVocabulary, separator: "\n- ")
        }
        return sections.isEmpty ? nil : sections.joined(separator: "\n\n")
    }
}

enum OpenAIRealtimeAPI {
    static let sampleRate = 24_000
    static let commitEventID = "speechkit_commit"

    struct SessionUpdate: Encodable {
        struct Session: Encodable {
            let type = "transcription"
            let audio: Audio
        }

        struct Audio: Encodable {
            let input: AudioInput
        }

        let type = "session.update"
        let session: Session

        init(configuration: OpenAIRealtimeSessionConfiguration) {
            session = Session(audio: Audio(input: AudioInput(configuration: configuration)))
        }
    }

    struct AudioInput: Encodable {
        struct Format: Encodable {
            let type = "audio/pcm"
            let rate = OpenAIRealtimeAPI.sampleRate
        }

        struct Transcription: Encodable {
            let model: String
            let language: String?
            let prompt: String?
            let delay: OpenAIRealtimeTranscriptionDelay?
        }

        struct NoiseReduction: Encodable {
            let type: OpenAIRealtimeNoiseReduction
        }

        struct SemanticVAD: Encodable {
            let type = "semantic_vad"
            let eagerness: OpenAIRealtimeSemanticVADEagerness
        }

        enum CodingKeys: String, CodingKey {
            case format
            case noiseReduction = "noise_reduction"
            case transcription
            case turnDetection = "turn_detection"
        }

        let configuration: OpenAIRealtimeSessionConfiguration

        var transcription: Transcription {
            Transcription(
                model: configuration.modelID,
                language: configuration.languageHints.count == 1 ? configuration.languageHints[0] : nil,
                prompt: configuration.transcriptionPrompt,
                delay: configuration.transcriptionDelay
            )
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(Format(), forKey: .format)
            try container.encodeIfPresent(configuration.noiseReduction.map(NoiseReduction.init(type:)), forKey: .noiseReduction)
            try container.encode(transcription, forKey: .transcription)

            switch configuration.turnDetection {
            case .disabled: try container.encodeNil(forKey: .turnDetection)
            case .semanticVAD(let eagerness): try container.encode(SemanticVAD(eagerness: eagerness), forKey: .turnDetection)
            }
        }
    }

    struct AppendAudio: Encodable {
        let type = "input_audio_buffer.append"
        let audio: String
    }

    struct CommitAudio: Encodable {
        let type = "input_audio_buffer.commit"
        let event_id = OpenAIRealtimeAPI.commitEventID
    }
}

struct OpenAIRealtimeDecoder: RealtimeEventDecoder {
    private struct Message: Decodable {
        struct ProviderError: Decodable {
            let message: String?
            let type: String?
            let code: String?
            let event_id: String?
        }

        let type: String
        let item_id: String?
        let transcript: String?
        let error: ProviderError?
    }

    private var voiceActivityItemIDs: Set<String> = []
    private var isSpeaking = false
    private var committedItemIDs: [String] = []
    private var completedTranscripts: [String: String] = [:]
    private var deliveredItemCount = 0
    private var finalItemCount: Int?

    mutating func decode(_ message: Data) throws -> [RealtimeServerEvent] {
        let message = try JSONDecoder().decode(Message.self, from: message)

        switch message.type {
        case "session.updated", "transcription_session.updated":
            return [.ready]
        case "input_audio_buffer.speech_started":
            isSpeaking = true
            return []
        case "input_audio_buffer.speech_stopped":
            isSpeaking = false
            voiceActivityItemIDs.insert(try itemID(of: message))
            return []
        case "input_audio_buffer.committed":
            let itemID = try itemID(of: message)
            committedItemIDs.append(itemID)
            if voiceActivityItemIDs.remove(itemID) == nil {
                isSpeaking = false
                finalItemCount = committedItemIDs.count
            }
        case "conversation.item.input_audio_transcription.completed":
            guard let transcript = message.transcript else { throw SpeechKitError.invalidResponse }
            completedTranscripts[try itemID(of: message)] = transcript
        case "error", "conversation.item.input_audio_transcription.failed":
            guard message.type == "error", message.error?.event_id == OpenAIRealtimeAPI.commitEventID, !isSpeaking else {
                let details = [message.error?.message, message.error?.type, message.error?.code].compactMap { $0 }.joined(separator: " ")
                throw RealtimeSessionError.server(message: "OpenAI realtime error: \(details.isEmpty ? "Unknown error" : details)")
            }
            finalItemCount = committedItemIDs.count
        default:
            return []
        }
        return deliverCompletedItems()
    }

    private func itemID(of message: Message) throws -> String {
        guard let itemID = message.item_id else { throw SpeechKitError.invalidResponse }
        return itemID
    }

    private mutating func deliverCompletedItems() -> [RealtimeServerEvent] {
        var events: [RealtimeServerEvent] = []
        while deliveredItemCount < committedItemIDs.count,
              let transcript = completedTranscripts.removeValue(forKey: committedItemIDs[deliveredItemCount]) {
            events.append(.transcription(.committedTranscript(transcript)))
            deliveredItemCount += 1
        }
        if let finalItemCount, deliveredItemCount >= finalItemCount {
            events.append(.transcription(.finalizationCompleted))
            self.finalItemCount = nil
        }
        return events
    }
}
