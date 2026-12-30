import Foundation
import Testing
@testable import SpeechKitCommand

struct InvocationTests {
    @Test func readsEveryTranscribeOptionInAnyOrder() throws {
        let invocation = try Invocation(arguments: [
            "transcribe", "--term", "Kajsa", "--provider", "azure", "talk.m4a", "--start", "600", "--term", "Stora Torg",
            "--duration", "12.5", "--language", "sv"
        ])
        #expect(invocation == .transcribe(.init(
            file: "talk.m4a", provider: .azure, language: "sv", terms: ["Kajsa", "Stora Torg"], start: 600, duration: 12.5
        )))
    }

    @Test(arguments: [
        ([], "a command is required"),
        (["listen"], "unknown command listen"),
        (["detect", "talk.wav"], "detect takes no arguments"),
        (["transcribe", "--provider", "azure"], "transcribe takes one file"),
        (["transcribe", "a.wav", "b.wav", "--provider", "azure"], "transcribe takes one file"),
        (["transcribe", "a.wav", "--provider", "azure", "--model", "x"], "unknown option --model"),
        (["transcribe", "a.wav", "--provider"], "--provider needs a value"),
        (["transcribe", "a.wav", "--language", "--provider", "azure"], "--language needs a value"),
        (["transcribe", "a.wav", "--provider", "azure", "--provider", "elevenlabs"], "--provider is given twice"),
        (["transcribe", "a.wav", "--provider", "azure", "--start", "-1"], "--start needs a number of seconds"),
        (["transcribe", "a.wav", "--provider", "azure", "--duration", "0"], "--duration needs a number of seconds")
    ])
    func rejectsWrongUsage(arguments: [String], message: String) {
        #expect(throws: UsageError(message: message)) { try Invocation(arguments: arguments) }
    }

    @Test(arguments: [["transcribe", "a.wav"], ["transcribe", "a.wav", "--provider", "openai"]])
    func neverPicksAProviderByItself(arguments: [String]) throws {
        let error = try #require(throws: UsageError.self) { try Invocation(arguments: arguments) }
        #expect(error.message.hasPrefix("--provider must be azure or elevenlabs"))
    }
}
