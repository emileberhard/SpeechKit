import Foundation
import Testing
@testable import SpeechKit

struct SpeechPlaybackAnalyzerTests {
    @Test(arguments: [(Float(0.2), Float(0.5)), (1, 1)])
    func visualizationNormalizesAndClampsTheLevel(amplitude: Float, expected: Float) {
        let samples = Array(repeating: amplitude, count: 2_048)
        let visualization = samples.withUnsafeBufferPointer {
            SpeechPlaybackAnalyzer().analyze(samples: $0, sampleRate: 24_000)
        }
        #expect(abs(visualization.level - expected) < 0.001)
    }

    @Test
    func silenceProducesAnEmptyVisualization() {
        let samples = Array(repeating: Float.zero, count: 1_024)
        let analyzer = SpeechPlaybackAnalyzer()

        let visualization = samples.withUnsafeBufferPointer {
            analyzer.analyze(samples: $0, sampleRate: 24_000)
        }

        #expect(visualization == .silence)
    }

    @Test(arguments: [(Float(440), 4), (Float(4_000), 10)])
    func dominantToneAppearsInItsFrequencyBand(frequency: Float, expectedBand: Int) {
        let sampleRate = Float(24_000)
        let samples = (0..<1_024).map { index in
            sin(2 * .pi * frequency * Float(index) / sampleRate) * 0.5
        }
        let analyzer = SpeechPlaybackAnalyzer()

        let visualization = samples.withUnsafeBufferPointer {
            analyzer.analyze(samples: $0, sampleRate: Double(sampleRate))
        }
        let dominantBand = visualization.frequencyBands.enumerated().max {
            $0.element < $1.element
        }?.offset

        #expect(dominantBand == expectedBand)
        #expect(visualization.frequencyBands[expectedBand] > 0.3)
    }

    @Test
    func visualizationUsesStableNormalizedShapes() {
        let samples = (0..<2_048).map { index in
            Float(sin(Double(index) * 0.07) * 0.4)
        }
        let analyzer = SpeechPlaybackAnalyzer()

        let visualization = samples.withUnsafeBufferPointer {
            analyzer.analyze(samples: $0, sampleRate: 24_000)
        }

        #expect(visualization.waveform.count == SpeechPlaybackVisualization.waveformSampleCount)
        #expect(visualization.frequencyBands.count == SpeechPlaybackVisualization.frequencyBandCount)
        #expect(visualization.waveform.contains { $0 < -0.9 })
        #expect(visualization.waveform.contains { $0 > 0.9 })
        #expect(visualization.waveform.allSatisfy { (-1...1).contains($0) })
        #expect(visualization.frequencyBands.allSatisfy { (0...1).contains($0) })
    }
}
