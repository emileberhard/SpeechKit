import Foundation
import Testing
@testable import SpeechKit

struct PCM16WAVFileTests {
    @Test func rejectsInvalidInputs() {
        #expect(throws: SpeechKitError.self) {
            _ = try PCM16WAVFile.data(pcmData: Data([0, 0]), sampleRate: 0)
        }
        #expect(throws: SpeechKitError.self) {
            _ = try PCM16WAVFile.data(pcmData: Data(), sampleRate: 16_000)
        }
    }
}
