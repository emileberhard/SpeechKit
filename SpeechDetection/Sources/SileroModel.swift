import Foundation
#if canImport(Accelerate)
import Accelerate
#endif

struct SileroModel: Sendable {
    struct State: Sendable {
        var hidden = [Float](repeating: 0, count: SileroModel.width)
        var cell = [Float](repeating: 0, count: SileroModel.width)
    }

    static let width = 128
    static let bundled = Result { try SileroModel(contentsOf: Bundle.module.url(forResource: "SileroVAD", withExtension: "weights")) }

    private static let window = 256
    private static let hop = 128
    private static let bins = 129

    private let spectrum: Layer
    private let encoder: [(layer: Layer, stride: Int)]
    private let input: Layer
    private let recurrent: Layer
    private let output: Layer

    init(contentsOf url: URL?) throws {
        guard let url else { throw VoiceActivityDetectorError.modelMissing }
        var weights = try Weights(Data(contentsOf: url))
        spectrum = try weights.layer(outputs: 2 * Self.bins, inputs: Self.window)
        encoder = [
            (try weights.layer(outputs: 128, inputs: 3 * Self.bins), 1),
            (try weights.layer(outputs: 64, inputs: 3 * 128), 2),
            (try weights.layer(outputs: 64, inputs: 3 * 64), 2),
            (try weights.layer(outputs: Self.width, inputs: 3 * 64), 1)
        ]
        input = try weights.layer(outputs: 4 * Self.width, inputs: Self.width)
        recurrent = try weights.layer(outputs: 4 * Self.width, inputs: Self.width)
        output = try weights.layer(outputs: 1, inputs: Self.width)
        guard weights.isEmpty else { throw VoiceActivityDetectorError.modelDamaged }
    }

    func probability(of samples: [Float], state: inout State) -> Float {
        var features = magnitudes(of: samples)
        for (layer, stride) in encoder { features = convolve(features, layer, stride: stride) }
        advance(&state, with: features)
        return Self.sigmoid(output.applied(to: state.hidden.map { max($0, 0) })[0])
    }

    private func magnitudes(of samples: [Float]) -> [Float] {
        let mirrored = samples + samples.dropLast().suffix(Self.window / 4).reversed()
        return stride(from: 0, through: mirrored.count - Self.window, by: Self.hop).flatMap { start in
            let parts = spectrum.applied(to: mirrored, at: start)
            return (0..<Self.bins).map { (parts[$0] * parts[$0] + parts[$0 + Self.bins] * parts[$0 + Self.bins]).squareRoot() }
        }
    }

    private func convolve(_ frames: [Float], _ layer: Layer, stride step: Int) -> [Float] {
        let channels = layer.inputs / 3
        let silence = [Float](repeating: 0, count: channels)
        let padded = silence + frames + silence
        return stride(from: 0, through: padded.count - layer.inputs, by: step * channels).flatMap { start in
            layer.applied(to: padded, at: start).map { max($0, 0) }
        }
    }

    private func advance(_ state: inout State, with features: [Float]) {
        let gates = zip(input.applied(to: features), recurrent.applied(to: state.hidden)).map(+)
        for index in 0..<Self.width {
            let admit = Self.sigmoid(gates[index])
            let keep = Self.sigmoid(gates[Self.width + index])
            let candidate = tanh(gates[2 * Self.width + index])
            let reveal = Self.sigmoid(gates[3 * Self.width + index])
            state.cell[index] = keep * state.cell[index] + admit * candidate
            state.hidden[index] = reveal * tanh(state.cell[index])
        }
    }

    private static func sigmoid(_ value: Float) -> Float { 1 / (1 + exp(-value)) }
}

private struct Layer: Sendable {
    let inputs: Int
    let weights: [Float]
    let biases: [Float]

    func applied(to values: [Float], at start: Int = 0) -> [Float] {
        precondition(start >= 0 && start + inputs <= values.count)
        return weights.withUnsafeBytes { weights in
            values.withUnsafeBytes { values in
                biases.indices.map { row in
                    biases[row] + Self.dot(weights.baseAddress! + 4 * row * inputs, values.baseAddress! + 4 * start, count: inputs)
                }
            }
        }
    }

    private static func dot(_ left: UnsafeRawPointer, _ right: UnsafeRawPointer, count: Int) -> Float {
        #if canImport(Accelerate)
        var sum: Float = 0
        vDSP_dotpr(left.assumingMemoryBound(to: Float.self), 1, right.assumingMemoryBound(to: Float.self), 1, &sum, vDSP_Length(count))
        return sum
        #else
        var sums = SIMD16<Float>.zero
        var offset = 0
        while offset + 64 <= 4 * count {
            sums += left.loadUnaligned(fromByteOffset: offset, as: SIMD16<Float>.self) * right.loadUnaligned(fromByteOffset: offset, as: SIMD16<Float>.self)
            offset += 64
        }
        var sum = sums.sum()
        while offset < 4 * count {
            sum += left.loadUnaligned(fromByteOffset: offset, as: Float.self) * right.loadUnaligned(fromByteOffset: offset, as: Float.self)
            offset += 4
        }
        return sum
        #endif
    }
}

private struct Weights {
    private var values: ArraySlice<Float>

    init(_ data: Data) throws {
        guard data.count.isMultiple(of: 4) else { throw VoiceActivityDetectorError.modelDamaged }
        values = data.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 4).map { Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self))) }
        }[...]
    }

    var isEmpty: Bool { values.isEmpty }

    mutating func layer(outputs: Int, inputs: Int) throws -> Layer {
        Layer(inputs: inputs, weights: try take(outputs * inputs), biases: try take(outputs))
    }

    private mutating func take(_ count: Int) throws -> [Float] {
        guard values.count >= count else { throw VoiceActivityDetectorError.modelDamaged }
        defer { values = values.dropFirst(count) }
        return Array(values.prefix(count))
    }
}
