import Foundation
import SpeechKit
import Testing
@testable import SpeechKitCommand

struct TranscribeTests {
    private let environment = ["SPEECHKIT_ROUTER_URL": "https://router.invalid", "SPEECHKIT_ROUTER_KEY": "unused"]

    @Test func aSpanPastTheEndIsEmptyWithoutAskingTheProvider() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).wav")
        try PCM16WAVFile.data(pcmData: Data(count: 32_000), sampleRate: 16_000).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let transcript = try await TranscribeOptions(file: file.path(), provider: .azure, start: 5).transcript(environment: environment)

        #expect(transcript.text.isEmpty)
        #expect(transcript.turns.isEmpty)
        #expect(transcript.warnings == ["\(file.path()) has no sound in that span"])
    }
}
