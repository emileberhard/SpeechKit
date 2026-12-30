import Foundation

struct UsageError: Error, Equatable {
    let message: String
}

struct TranscribeOptions: Equatable {
    enum Provider: String, CaseIterable {
        case azure, elevenlabs
    }

    let file: String
    let provider: Provider
    var language: String?
    var terms: [String] = []
    var start = 0.0
    var duration: Double?
}

enum Invocation: Equatable {
    case help
    case detect
    case transcribe(TranscribeOptions)

    static let usage = """
    speechkit transcribe FILE --provider azure|elevenlabs [options]
        Transcribe any audio or video file that ffmpeg reads and print one JSON object:
        {provider, model, language, text, warnings,
         turns: [{speaker, start, end, text, words: [{text, start, end}]}]}
        Times are seconds from the start of the file. A speaker's number holds within
        one run only. language and speaker are left out when the provider names none.
        Words the provider gives no times for are only in the top-level text. A span
        without sound, such as one past the end, gives empty text and a warning.
          --language CODE    the spoken language, such as sv; detected by default
          --term TEXT        a name or word to listen for; repeat for more
          --start SECONDS    where in the file to begin
          --duration SECONDS how much of the file to transcribe
        SPEECHKIT_ROUTER_URL and SPEECHKIT_ROUTER_KEY give the llm-router to send it through.

    speechkit detect
        Read 16 kHz mono 16-bit little-endian PCM from standard input and print one line per
        512 samples as soon as they arrive: {"sample":0,"speech":0.97}

    Exit status: 0 done, 1 failed, 2 wrong usage.
    """

    init(arguments: [String]) throws(UsageError) {
        switch arguments.first {
        case "help", "--help", "-h":
            self = .help
        case "detect":
            guard arguments.count == 1 else { throw UsageError(message: "detect takes no arguments") }
            self = .detect
        case "transcribe":
            self = arguments.contains("--help") ? .help : .transcribe(try Self.transcribe(arguments.dropFirst()))
        case let command?:
            throw UsageError(message: "unknown command \(command)")
        case nil:
            throw UsageError(message: "a command is required")
        }
    }

    private static func transcribe(_ arguments: ArraySlice<String>) throws(UsageError) -> TranscribeOptions {
        var files: [String] = []
        var terms: [String] = []
        var values: [String: String] = [:]
        var remaining = arguments
        while let argument = remaining.popFirst() {
            guard argument.hasPrefix("-") else {
                files.append(argument)
                continue
            }
            guard ["--provider", "--language", "--term", "--start", "--duration"].contains(argument) else {
                throw UsageError(message: "unknown option \(argument)")
            }
            guard let value = remaining.popFirst(), !value.isEmpty, !value.hasPrefix("--") else {
                throw UsageError(message: "\(argument) needs a value")
            }
            if argument == "--term" {
                terms.append(value)
            } else if values.updateValue(value, forKey: argument) != nil {
                throw UsageError(message: "\(argument) is given twice")
            }
        }
        guard files.count == 1 else { throw UsageError(message: "transcribe takes one file") }
        guard let provider = values["--provider"].flatMap(TranscribeOptions.Provider.init) else {
            let names = TranscribeOptions.Provider.allCases.map(\.rawValue).joined(separator: " or ")
            throw UsageError(message: "--provider must be \(names); it decides who receives the sound and which account pays")
        }
        return TranscribeOptions(
            file: files[0], provider: provider, language: values["--language"], terms: terms,
            start: try seconds("--start", in: values, from: 0) ?? 0,
            duration: try seconds("--duration", in: values, from: .leastNonzeroMagnitude)
        )
    }

    private static func seconds(_ option: String, in values: [String: String], from minimum: Double) throws(UsageError) -> Double? {
        guard let value = values[option] else { return nil }
        guard let seconds = Double(value), seconds.isFinite, seconds >= minimum else {
            throw UsageError(message: "\(option) needs a number of seconds")
        }
        return seconds
    }
}
