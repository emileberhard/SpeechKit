import Accelerate
import CoreML
import Foundation
import VoicePrints

public nonisolated enum SpeakerModel: VoicePrintModel {
    public static let version = "redimnet2-plus-b6-8c27e71-fp16-2s"
    public static let dimension = 192
}

public actor SpeakerEmbedder {
    public static let sampleRate = 16_000
    static let windowSamples = 2 * sampleRate

    private let model: MLModel

    public init() throws {
        try self.init(modelURL: Self.requireModelURL())
    }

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

    func embedding(ofWindow samples: [Float]) throws -> VoicePrint<SpeakerModel> {
        guard !samples.isEmpty else { throw SpeakerEmbedderError.emptyAudio }
        precondition(samples.count <= Self.windowSamples)
        let input = try MLMultiArray(shape: [1, NSNumber(value: Self.windowSamples)], dataType: .float32)
        input.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            for index in buffer.indices { buffer[index] = samples[index % samples.count] }
        }
        let output = try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["audio": input]))
        guard let embedding = output.featureValue(for: "embedding")?.multiArrayValue,
              let print = VoicePrint<SpeakerModel>(normalizing: (0..<embedding.count).map { embedding[$0].floatValue })
        else { throw SpeakerEmbedderError.unusableOutput }
        return print
    }

    public func embedding(of samples: [Float]) throws -> VoicePrint<SpeakerModel> {
        let last = max(0, samples.count - Self.windowSamples)
        let starts = Array(stride(from: 0, to: last, by: Self.windowSamples)) + [last]
        let windows = try starts.map { start in
            try Task.checkCancellation()
            return try embedding(ofWindow: Array(samples[start..<min(start + Self.windowSamples, samples.count)]))
        }
        return VoicePrint<SpeakerModel>.mean(of: windows)!
    }
}

nonisolated enum SpeakerEmbedderError: Error, Equatable {
    case emptyAudio
    case unusableOutput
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
