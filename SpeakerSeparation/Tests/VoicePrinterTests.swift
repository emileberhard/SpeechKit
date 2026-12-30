import Foundation
import Testing
import SpeakerSeparation
import VoicePrints

private enum Loudness: VoicePrintModel {
    static let version = "loudest-quietest-mean"
    static let dimension = 3
}

private enum Wider: VoicePrintModel {
    static let version = "wider"
    static let dimension = 4
}

private let library = ProcessInfo.processInfo.environment["ONNXRUNTIME_LIBRARY"].map { URL(filePath: $0) }

@Suite(.enabled(if: library != nil, "ONNXRUNTIME_LIBRARY names the runtime"))
struct VoicePrinterTests {
    private static let model = Bundle.module.url(forResource: "LoudestQuietestMean", withExtension: "onnx")!

    @Test func aPrintIsTheModelsAnswerInUnitLength() async throws {
        let printer = try VoicePrinter<Loudness>(library: #require(library), model: Self.model, threads: 1)
        #expect(try await printer.print(of: [6, 0, -3, 5]) == VoicePrint(normalizing: [6, -3, 2]))
        #expect(try await printer.print(of: [1, 1]) == VoicePrint(normalizing: [1, 1, 1]))
    }

    @Test func soundWithoutAVoiceThrows() async throws {
        let printer = try VoicePrinter<Loudness>(library: #require(library), model: Self.model, threads: 1)
        await #expect(throws: SpeakerSeparationError.noVoice) { try await printer.print(of: [0, 0]) }
    }

    @Test func anotherModelsPrintIsRefused() async throws {
        let printer = try VoicePrinter<Wider>(library: #require(library), model: Self.model, threads: 1)
        await #expect(throws: SpeakerSeparationError.unusableModel) { try await printer.print(of: [1, 2]) }
    }

    @Test func aFileThatIsNoModelIsReported() throws {
        #expect {
            try VoicePrinter<Loudness>(library: #require(library), model: #require(library), threads: 1)
        } throws: { error in
            guard case SpeakerSeparationError.engine = error else { return false }
            return true
        }
    }
}
