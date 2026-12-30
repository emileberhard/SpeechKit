import Foundation
import SpeechDetection

struct FrameScorer {
    static let frameBytes = VoiceActivityDetector.frameSamples * MemoryLayout<Int16>.size

    private var detector: VoiceActivityDetector
    private var sample = 0

    init() throws {
        detector = try VoiceActivityDetector()
    }

    mutating func line(for frame: UnsafeRawBufferPointer) throws -> String {
        let samples = (0..<VoiceActivityDetector.frameSamples).map { index in
            Float(Int16(littleEndian: frame.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32_768
        }
        let speech = try detector.probability(ofFrame: samples)
        defer { sample += samples.count }
        return "{\"sample\":\(sample),\"speech\":\(speech)}\n"
    }

    static func run(from input: Int32, to output: Int32) throws {
        var scorer = try FrameScorer()
        var frame = [UInt8](repeating: 0, count: frameBytes)
        while try frame.withUnsafeMutableBytes({ try fill($0, from: input) }) {
            let line = try frame.withUnsafeBytes { try scorer.line(for: $0) }
            var pending = Array(line.utf8)[...]
            while !pending.isEmpty {
                let count = pending.withUnsafeBytes { write(output, $0.baseAddress, $0.count) }
                guard count > 0 else { throw CommandFailure("could not write the result") }
                pending.removeFirst(count)
            }
        }
    }

    private static func fill(_ frame: UnsafeMutableRawBufferPointer, from input: Int32) throws -> Bool {
        var filled = 0
        while filled < frame.count {
            let count = read(input, frame.baseAddress! + filled, frame.count - filled)
            guard count >= 0 else { throw CommandFailure("could not read the sound") }
            guard count > 0 else { return false }
            filled += count
        }
        return true
    }
}
