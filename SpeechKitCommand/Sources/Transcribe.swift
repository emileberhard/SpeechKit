import Foundation
import SpeechKit

struct CommandFailure: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

struct Transcript: Encodable {
    struct Word: Encodable {
        let text: String
        let start: Double
        let end: Double
    }

    struct Turn: Encodable {
        let speaker: Int?
        let start: Double
        let end: Double
        let text: String
        let words: [Word]
    }

    let provider: TranscribeOptions.Provider
    let model: String?
    let language: String?
    let text: String
    let turns: [Turn]
    let warnings: [String]

    init(silentSpanOf file: String, provider: TranscribeOptions.Provider) {
        self.provider = provider
        model = nil
        language = nil
        text = ""
        turns = []
        warnings = ["\(file) has no sound in that span"]
    }

    init(_ transcript: TimedTranscript, provider: TranscribeOptions.Provider, startingAt start: Double) {
        func seconds(_ time: Duration) -> Double {
            ((start + time / .seconds(1)) * 1_000).rounded() / 1_000
        }
        self.provider = provider
        model = transcript.result.modelID
        language = transcript.result.languageCode
        text = transcript.result.text
        warnings = transcript.result.warnings
        turns = transcript.turns.map { turn in
            Turn(
                speaker: turn.speaker, start: seconds(turn.range.lowerBound), end: seconds(turn.range.upperBound), text: turn.text,
                words: turn.words.map { Word(text: $0.text, start: seconds($0.range.lowerBound), end: seconds($0.range.upperBound)) }
            )
        }
    }

    func json() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self) + Data("\n".utf8)
    }
}

extension TranscribeOptions.Provider: Encodable {}

extension TranscribeOptions {
    private static let sampleRate = 16_000

    func transcript(environment: [String: String]) async throws -> Transcript {
        let access = SpeechProviderAccess.router(try Self.router(environment))
        let sound = try decodedAudio()
        guard !sound.isEmpty else { return Transcript(silentSpanOf: file, provider: provider) }
        let request = TranscriptionRequest(
            audio: try TranscriptionAudio(
                data: PCM16WAVFile.data(pcmData: sound, sampleRate: Self.sampleRate),
                fileName: "audio.wav", mimeType: "audio/wav", fileExtension: "wav"
            ),
            languageHints: language.map { [$0] } ?? [], customVocabulary: terms
        )
        let transcript = switch provider {
        case .azure:
            try await AzureSpeechTranscriptionProvider(configuration: .init(access: access, model: .maiTranscribe25)).transcribeTimed(request)
        case .elevenlabs:
            try await ElevenLabsTranscriptionProvider(configuration: .init(access: access)).transcribeTimed(request)
        }
        return Transcript(transcript, provider: provider, startingAt: start)
    }

    private static func router(_ environment: [String: String]) throws -> LLMRouter {
        guard let origin = environment["SPEECHKIT_ROUTER_URL"].flatMap(URL.init), let key = environment["SPEECHKIT_ROUTER_KEY"] else {
            throw CommandFailure("set SPEECHKIT_ROUTER_URL and SPEECHKIT_ROUTER_KEY")
        }
        return try LLMRouter(origin: origin, key: key)
    }

    private func decodedAudio() throws -> Data {
        let output = Pipe()
        let ffmpeg = Process()
        ffmpeg.executableURL = URL(filePath: "/usr/bin/env")
        ffmpeg.arguments = ["ffmpeg", "-v", "error", "-nostdin", "-ss", String(start)]
            + (duration.map { ["-t", String($0)] } ?? [])
            + ["-i", file, "-map", "0:a:0", "-ac", "1", "-af", "aresample=\(Self.sampleRate):first_pts=0", "-f", "s16le", "pipe:1"]
        ffmpeg.standardOutput = output
        try ffmpeg.run()
        let audio = try output.fileHandleForReading.readToEnd() ?? Data()
        ffmpeg.waitUntilExit()
        guard ffmpeg.terminationStatus == 0 else { throw CommandFailure("ffmpeg could not read \(file)") }
        return audio
    }
}
