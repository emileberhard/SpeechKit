import Foundation

public struct AssemblyAIRealtimeSessionConfiguration: Sendable {
    public let access: SpeechProviderAccess
    public let keyterms: [String]
    public let languageHints: [String]

    public init(
        access: SpeechProviderAccess,
        keyterms: [String] = [],
        languageHints: [String] = []
    ) throws {
        let keyterms = CustomVocabulary.normalized(keyterms)
        guard keyterms == Self.compatibleKeyterms(from: keyterms) else {
            throw SpeechKitError.invalidConfiguration("AssemblyAI realtime accepts 100 keyterms of at most 50 characters")
        }

        self.access = access
        self.keyterms = keyterms
        self.languageHints = distinctBaseLanguageCodes(from: languageHints)
    }

    public static func compatibleKeyterms(from vocabulary: [String]) -> [String] {
        Array(CustomVocabulary.normalized(vocabulary).filter { $0.count <= 50 }.prefix(100))
    }
}

struct AssemblyAIRealtimeCommand: Encodable {
    static let forceEndpoint = Self(type: "ForceEndpoint")
    static let terminate = Self(type: "Terminate")

    let type: String
}

struct AssemblyAIRealtimeDecoder: RealtimeEventDecoder {
    private struct Message: Decodable {
        let type: String
        let end_of_turn: Bool?
        let transcript: String?
        let error_code: Int?
        let error: String?
    }

    func decode(_ message: Data) throws -> [RealtimeServerEvent] {
        let message = try JSONDecoder().decode(Message.self, from: message)

        switch message.type {
        case "Begin":
            return [.ready]
        case "Turn":
            guard let endOfTurn = message.end_of_turn, let transcript = message.transcript else {
                throw SpeechKitError.invalidResponse
            }
            return endOfTurn ? [.transcription(.committedTranscript(transcript))] : []
        case "Termination":
            return [.transcription(.finalizationCompleted), .terminated]
        case "Error":
            let code = message.error_code.map { " (\($0))" } ?? ""
            throw RealtimeSessionError.server(message: "AssemblyAI realtime error\(code): \(message.error ?? "Unknown error")")
        default:
            return []
        }
    }
}
