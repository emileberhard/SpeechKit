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
        self.access = access
        self.keyterms = try Self.keytermLimits.validated(keyterms)
        self.languageHints = distinctBaseLanguageCodes(from: languageHints)
    }

    private static let keytermLimits = RealtimeKeytermLimits(provider: "AssemblyAI", count: 100, characters: 50)

    public static func compatibleKeyterms(from vocabulary: [String]) -> [String] {
        keytermLimits.compatible(from: vocabulary)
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
