import Accelerate
import CoreML
import Foundation

nonisolated struct SpeakerEmbedding: Codable, Equatable, Sendable {
    let values: [Float]

    init(normalizing values: [Float]) {
        let norm = sqrt(vDSP.sumOfSquares(values))
        self.values = norm > 0 ? vDSP.divide(values, norm) : values
    }

    func similarity(to other: SpeakerEmbedding) -> Float {
        vDSP.dot(values, other.values)
    }

    static func mean(of embeddings: [SpeakerEmbedding], weights: [Float]? = nil) -> SpeakerEmbedding? {
        guard let first = embeddings.first else { return nil }
        var sum = [Float](repeating: 0, count: first.values.count)
        for (index, embedding) in embeddings.enumerated() {
            sum = vDSP.add(multiplication: (embedding.values, weights?[index] ?? 1), sum)
        }
        return SpeakerEmbedding(normalizing: sum)
    }
}

actor SpeakerEmbedder {
    static let modelVersion = "redimnet2-plus-b6-8c27e71-fp16-2s"
    static let sampleRate = 16_000
    static let windowSamples = 2 * sampleRate

    private let model: MLModel

    init(modelURL: URL) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: modelURL, configuration: configuration)
    }

    static var bundledModelURL: URL? {
        Bundle.module.url(forResource: "SpeakerModel", withExtension: "mlmodelc")
    }

    static func requireModelURL() throws -> URL {
        guard let url = bundledModelURL else { throw VoiceFilterError.modelMissing }
        return url
    }

    func embedding(ofWindow samples: [Float]) throws -> SpeakerEmbedding {
        guard !samples.isEmpty else { throw SpeakerEmbedderError.emptyAudio }
        precondition(samples.count <= Self.windowSamples)
        let input = try MLMultiArray(shape: [1, NSNumber(value: Self.windowSamples)], dataType: .float32)
        input.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            for index in buffer.indices { buffer[index] = samples[index % samples.count] }
        }
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": input]))
        guard let embedding = output.featureValue(for: "embedding")?.multiArrayValue else { throw SpeakerEmbedderError.missingOutput }
        return SpeakerEmbedding(normalizing: (0..<embedding.count).map { embedding[$0].floatValue })
    }

    func embedding(of samples: [Float]) throws -> SpeakerEmbedding {
        let last = max(0, samples.count - Self.windowSamples)
        let starts = Array(stride(from: 0, to: last, by: Self.windowSamples)) + [last]
        let windows = try starts.map { start in
            try Task.checkCancellation()
            return try embedding(ofWindow: Array(samples[start..<min(start + Self.windowSamples, samples.count)]))
        }
        return SpeakerEmbedding.mean(of: windows)!
    }
}

nonisolated enum SpeakerEmbedderError: Error, Equatable {
    case emptyAudio
    case missingOutput
}

nonisolated enum PCM16Samples {
    static func floats(_ data: Data) -> [Float] {
        var samples = [Int16](repeating: 0, count: data.count / 2)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        var output = [Float](repeating: 0, count: samples.count)
        vDSP.convertElements(of: samples, to: &output)
        return vDSP.divide(output, 32_768)
    }
}
