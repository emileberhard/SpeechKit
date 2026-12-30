public protocol VoicePrintModel: Sendable {
    static var version: String { get }
    static var dimension: Int { get }
}

public struct VoicePrint<Model: VoicePrintModel>: Equatable, Sendable {
    public let values: [Float]

    public init?(normalizing values: [Float]) {
        let length = Self.length(of: values)
        guard values.count == Model.dimension, length.isNormal else { return nil }
        self.values = values.map { $0 / length }
    }

    public func similarity(to other: VoicePrint) -> Float {
        var similarity: Float = 0
        for index in values.indices { similarity += values[index] * other.values[index] }
        return similarity
    }

    public static func mean(of prints: [VoicePrint], weights: [Float]? = nil) -> VoicePrint? {
        precondition(weights == nil || weights?.count == prints.count, "Every voice print needs its own weight")
        var sum = [Float](repeating: 0, count: Model.dimension)
        for (index, print) in prints.enumerated() {
            let weight = weights?[index] ?? 1
            for (position, value) in print.values.enumerated() { sum[position] += value * weight }
        }
        return VoicePrint(normalizing: sum)
    }

    private static func length(of values: [Float]) -> Float {
        values.reduce(0) { $0 + $1 * $1 }.squareRoot()
    }
}

extension VoicePrint: Codable {
    private enum CodingKeys: String, CodingKey {
        case model, values
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let model = try container.decode(String.self, forKey: .model)
        guard model == Model.version else {
            throw DecodingError.dataCorruptedError(forKey: .model, in: container,
                debugDescription: "The voice print was made by \(model), not \(Model.version)")
        }
        values = try container.decode([Float].self, forKey: .values)
        guard values.count == Model.dimension, abs(Self.length(of: values) - 1) < 0.001 else {
            throw DecodingError.dataCorruptedError(forKey: .values, in: container,
                debugDescription: "The voice print is not \(Model.dimension) numbers of unit length")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Model.version, forKey: .model)
        try container.encode(values, forKey: .values)
    }
}
