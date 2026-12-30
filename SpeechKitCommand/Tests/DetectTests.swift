import Foundation
import Testing
@testable import SpeechKitCommand

struct DetectTests {
    @Test func answersEachFrameBeforeTheNextOneArrives() async throws {
        let input = Pipe()
        let output = Pipe()
        let scoring = Task.detached {
            defer { try? output.fileHandleForWriting.close() }
            try FrameScorer.run(from: input.fileHandleForReading.fileDescriptor, to: output.fileHandleForWriting.fileDescriptor)
        }
        let loudest = Data([0x00, 0x80])
        let frame = (0..<512).reduce(into: Data()) { data, _ in data += loudest }
        try input.fileHandleForWriting.write(contentsOf: frame.prefix(1))
        try input.fileHandleForWriting.write(contentsOf: frame.dropFirst())
        #expect(try line(from: output).sample == 0)
        try input.fileHandleForWriting.write(contentsOf: frame + frame + frame.prefix(700))
        #expect(try line(from: output).sample == 512)
        #expect(try line(from: output).sample == 1_024)
        try input.fileHandleForWriting.close()
        try await scoring.value
        #expect(try output.fileHandleForReading.readToEnd() == nil)
    }

    private struct Line: Decodable {
        let sample: Int
        let speech: Double
    }

    private func line(from pipe: Pipe) throws -> Line {
        var bytes = Data()
        while let byte = try pipe.fileHandleForReading.read(upToCount: 1), byte != Data("\n".utf8) { bytes += byte }
        return try JSONDecoder().decode(Line.self, from: bytes)
    }
}
