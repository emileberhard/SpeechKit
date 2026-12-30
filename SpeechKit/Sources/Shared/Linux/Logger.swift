struct Logger: Sendable {
    init(subsystem: String, category: String) {}

    func info(_ message: LogMessage) {}
    func notice(_ message: LogMessage) {}
    func warning(_ message: LogMessage) {}
    func error(_ message: LogMessage) {}
}

struct LogMessage: ExpressibleByStringInterpolation {
    enum Privacy {
        case `public`
    }

    struct StringInterpolation: StringInterpolationProtocol {
        init(literalCapacity: Int, interpolationCount: Int) {}

        mutating func appendLiteral(_ literal: String) {}
        mutating func appendInterpolation(_ value: @autoclosure () -> some Any, privacy: Privacy) {}
    }

    init(stringLiteral value: String) {}
    init(stringInterpolation: StringInterpolation) {}
}
