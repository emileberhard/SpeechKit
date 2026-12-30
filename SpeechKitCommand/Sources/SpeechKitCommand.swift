import Foundation

@main
struct SpeechKitCommand {
    static func main() async {
        do {
            switch try Invocation(arguments: Array(CommandLine.arguments.dropFirst())) {
            case .help:
                print(Invocation.usage)
            case .detect:
                try FrameScorer.run(from: STDIN_FILENO, to: STDOUT_FILENO)
            case .transcribe(let options):
                let transcript = try await options.transcript(environment: ProcessInfo.processInfo.environment)
                try FileHandle.standardOutput.write(contentsOf: transcript.json())
            }
        } catch let error as UsageError {
            stop(2, "\(error.message)\n\n\(Invocation.usage)")
        } catch {
            stop(1, error.localizedDescription)
        }
    }

    private static func stop(_ status: Int32, _ reason: String) -> Never {
        FileHandle.standardError.write(Data("speechkit: \(reason)\n".utf8))
        exit(status)
    }
}
