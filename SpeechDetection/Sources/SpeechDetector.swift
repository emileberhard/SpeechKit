public struct SpeechDetector: Sendable {
    public static let frameSamples = 512
    private static let contextSamples = 64

    private let model: SileroModel
    private var state = SileroModel.State()
    private var context = [Float](repeating: 0, count: contextSamples)

    public init() throws {
        model = try SileroModel.bundled.get()
    }

    public mutating func probability(ofFrame samples: [Float]) throws -> Float {
        guard samples.count == Self.frameSamples else { throw SpeechDetectorError.frameLength(samples.count) }
        let probability = model.probability(of: context + samples, state: &state)
        context = Array(samples.suffix(Self.contextSamples))
        return probability
    }
}

public enum SpeechDetectorError: Error, Equatable {
    case frameLength(Int)
    case modelMissing
    case modelDamaged
}
