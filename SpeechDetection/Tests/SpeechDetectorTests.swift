import Foundation
import Testing
@testable import SpeechDetection

struct SpeechDetectorTests {
    private func fixture(_ name: String, _ type: String) throws -> Data {
        try Data(contentsOf: #require(Bundle.module.url(forResource: name, withExtension: type)))
    }

    private func frames() throws -> [[Float]] {
        let bytes = try fixture("speech", "s16le")
        let samples = stride(from: 0, to: bytes.count, by: 2).map { Float(Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)) / 32_768 }
        return stride(from: 0, to: samples.count, by: SpeechDetector.frameSamples).map { Array(samples[$0..<$0 + SpeechDetector.frameSamples]) }
    }

    @Test func givesTheOriginalModelsProbabilities() throws {
        let expected = try JSONDecoder().decode([Float].self, from: fixture("SileroReference", "json"))
        var detector = try SpeechDetector()
        let actual = try frames().map { try detector.probability(ofFrame: $0) }
        #expect(expected.count(where: { $0 > 0.9 }) > 40 && expected.count(where: { $0 < 0.1 }) > 20)
        #expect(actual.count == expected.count)
        #expect(zip(actual, expected).allSatisfy { abs($0 - $1) < 0.001 })
    }

    @Test func keepsStreamsApart() throws {
        let frames = try frames()
        var alone = try SpeechDetector(), first = try SpeechDetector(), second = try SpeechDetector()
        for (frame, other) in zip(frames.prefix(60), frames.reversed()) {
            let expected = try alone.probability(ofFrame: frame)
            #expect(try first.probability(ofFrame: frame) == expected)
            _ = try second.probability(ofFrame: other)
        }
    }

    @Test func refusesOtherFrameLengths() throws {
        var detector = try SpeechDetector()
        #expect(throws: SpeechDetectorError.frameLength(511)) { try detector.probability(ofFrame: Array(repeating: 0, count: 511)) }
    }

    @Test func refusesADamagedModel() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data(count: 4_096).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: SpeechDetectorError.modelDamaged) { try SileroModel(contentsOf: url) }
    }
}
