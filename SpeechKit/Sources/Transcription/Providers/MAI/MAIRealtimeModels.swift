import Foundation

public enum MAIRealtimeEvent: Sendable, Equatable {
    case finalized(String)
    case provisional(String)
    case completed
}

public struct MAIRealtimeSessionConfiguration: Sendable {
    public let access: SpeechProviderAccess
    public let language: String
    public let modelID: String

    public init(access: SpeechProviderAccess, language: String, modelID: String = "mai-transcribe-2-streaming") {
        self.access = access
        self.language = language
        self.modelID = modelID
    }
}

enum MAIRealtimeMessage: Sendable, Equatable {
    case sessionUpdated
    case transcription(MAIRealtimeEvent)

    var event: MAIRealtimeEvent? {
        guard case .transcription(let event) = self else { return nil }
        return event
    }
}

enum MAIRealtimeAPI {
    static let shortestAudio = Data(count: MAIRealtimeSession.sampleRate / 10 * MemoryLayout<Int16>.size)

    struct SessionUpdate: Encodable {
        private let configuration: MAIRealtimeSessionConfiguration

        init(_ configuration: MAIRealtimeSessionConfiguration) {
            self.configuration = configuration
        }

        private enum CodingKeys: String, CodingKey {
            case type, session, audio, input, format, rate, transcription, model, language
            case turnDetection = "turn_detection"
            case noiseReduction = "noise_reduction"
        }

        func encode(to encoder: any Encoder) throws {
            var message = encoder.container(keyedBy: CodingKeys.self)
            try message.encode("session.update", forKey: .type)
            var session = message.nestedContainer(keyedBy: CodingKeys.self, forKey: .session)
            try session.encode("transcription", forKey: .type)
            var audio = session.nestedContainer(keyedBy: CodingKeys.self, forKey: .audio)
            var input = audio.nestedContainer(keyedBy: CodingKeys.self, forKey: .input)
            var format = input.nestedContainer(keyedBy: CodingKeys.self, forKey: .format)
            try format.encode("audio/pcm", forKey: .type)
            try format.encode(MAIRealtimeSession.sampleRate, forKey: .rate)
            var transcription = input.nestedContainer(keyedBy: CodingKeys.self, forKey: .transcription)
            try transcription.encode(configuration.modelID, forKey: .model)
            try transcription.encode(configuration.language, forKey: .language)
            try input.encodeNil(forKey: .turnDetection)
            try input.encodeNil(forKey: .noiseReduction)
        }
    }

    struct AppendAudio: Encodable {
        let type = "input_audio_buffer.append"
        let audio: Data

        init(_ audio: Data) {
            self.audio = audio
        }
    }

    struct Commit: Encodable {
        let type = "input_audio_buffer.commit"
    }

    private struct ServerMessage: Decodable {
        struct Failure: Decodable {
            let message: String?
        }

        let type: String
        let delta: String?
        let intermediate: String?
        let error: Failure?
    }

    @Sendable static func decode(_ data: Data) throws -> MAIRealtimeMessage? {
        let message = try JSONDecoder().decode(ServerMessage.self, from: data)
        switch message.type {
        case "session.updated":
            return .sessionUpdated
        case "conversation.item.input_audio_transcription.delta":
            return .transcription(.finalized(try required(message.delta)))
        case "conversation.item.input_audio_transcription.intermediate":
            return .transcription(.provisional(try required(message.intermediate)))
        case "conversation.item.input_audio_transcription.completed":
            return .transcription(.completed)
        case "error", "conversation.item.input_audio_transcription.failed":
            throw SpeechKitError.providerFailure(message.error?.message ?? message.type)
        default:
            return nil
        }
    }

    private static func required(_ text: String?) throws -> String {
        guard let text else { throw SpeechKitError.invalidResponse }
        return text
    }
}
