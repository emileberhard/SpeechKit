import Foundation

public protocol VoicePrintModel: Sendable {
    static var version: String { get }
}

public struct VoicePrint<Model: VoicePrintModel>: Equatable, Sendable {
    public let values: [Float]

    public init(normalizing values: [Float]) {
        let norm = values.reduce(0) { $0 + $1 * $1 }.squareRoot()
        self.values = norm > 0 ? values.map { $0 / norm } : values
    }

    public func similarity(to other: VoicePrint) -> Float {
        zip(values, other.values).reduce(0) { $0 + $1.0 * $1.1 }
    }

    public static func mean(of prints: [VoicePrint], weights: [Float]? = nil) -> VoicePrint? {
        guard let first = prints.first else { return nil }
        var sum = [Float](repeating: 0, count: first.values.count)
        for (index, print) in prints.enumerated() {
            let weight = weights?[index] ?? 1
            for (position, value) in print.values.enumerated() { sum[position] += value * weight }
        }
        return VoicePrint(normalizing: sum)
    }
}

extension VoicePrint: Codable {
    private enum CodingKeys: String, CodingKey {
        case model, values
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let model = try container.decodeIfPresent(String.self, forKey: .model), model != Model.version {
            throw DecodingError.dataCorruptedError(forKey: .model, in: container,
                debugDescription: "The voice print was made by \(model), not \(Model.version)")
        }
        values = try container.decode([Float].self, forKey: .values)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Model.version, forKey: .model)
        try container.encode(values, forKey: .values)
    }
}
