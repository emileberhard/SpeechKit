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

    @Test func soundThatStartsLateKeepsItsPlaceInTheFile() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: file) }
        let ffmpeg = try Process.run(URL(filePath: "/usr/bin/env"), arguments: [
            "ffmpeg", "-v", "error", "-nostdin", "-f", "lavfi", "-i", "color=size=16x16:rate=10:duration=3",
            "-itsoffset", "2", "-f", "lavfi", "-i", "sine=duration=1", "-c:v", "mjpeg", "-c:a", "pcm_s16le", file.path()
        ])
        ffmpeg.waitUntilExit()

        let whole = try TranscribeOptions(file: file.path(), provider: .azure).decodedAudio()
        let end = try TranscribeOptions(file: file.path(), provider: .azure, start: 1).decodedAudio()

        #expect((95_000...97_000).contains(whole.count))
        #expect((63_000...65_000).contains(end.count))
        #expect(whole.prefix(60_000).allSatisfy { $0 == 0 })
        #expect(end.prefix(28_000).allSatisfy { $0 == 0 })
        #expect(whole.suffix(28_000).contains { $0 != 0 })
    }
}
