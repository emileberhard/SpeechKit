public struct VoiceActivityDetector: Sendable {
    public static let sampleRate = 16_000
    public static let frameSamples = 512
    private static let contextSamples = 64

    private let model: SileroModel
    private var state = SileroModel.State()
    private var context = [Float](repeating: 0, count: contextSamples)

    public init() throws {
        model = try SileroModel.bundled.get()
    }

    public mutating func probability(ofFrame samples: [Float]) throws -> Float {
        guard samples.count == Self.frameSamples else { throw VoiceActivityDetectorError.frameLength(samples.count) }
        guard samples.allSatisfy({ (-1...1).contains($0) }) else { throw VoiceActivityDetectorError.sampleOutOfRange }
        let probability = model.probability(of: context + samples, state: &state)
        context = Array(samples.suffix(Self.contextSamples))
        return probability
    }
}

public enum VoiceActivityDetectorError: Error, Equatable, Sendable {
    case frameLength(Int)
    case sampleOutOfRange
    case modelMissing
    case modelDamaged
}
