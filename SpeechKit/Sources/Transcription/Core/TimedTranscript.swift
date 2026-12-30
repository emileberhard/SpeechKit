import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct TimedTranscript: Sendable {
    public struct Word: Equatable, Sendable {
        public let text: String
        public let range: Range<Duration>
    }

    public struct Turn: Equatable, Sendable {
        public let speaker: Int?
        public let range: Range<Duration>
        public let text: String
        public let words: [Word]
    }

    public let result: TranscriptionResult
    public let turns: [Turn]
}

enum FileTranscription {
    static let responseTimeout: Duration = .seconds(300)
    private static let maximumRetries = 4
    private static let longestWait = 60.0

    static func send(_ attempt: () async throws -> (Data, HTTPURLResponse)) async throws -> (Data, HTTPURLResponse) {
        var retries = 0
        while true {
            let (data, response) = try await attempt()
            guard [408, 429, 500, 502, 503, 504].contains(response.statusCode), retries < maximumRetries else {
                return (data, response)
            }
            let requested = response.value(forHTTPHeaderField: "Retry-After").map { Double($0) ?? .infinity }
            let wait = max(0, requested ?? Double(1 << retries) * .random(in: 0.5...1.5))
            guard wait <= longestWait else { return (data, response) }
            retries += 1
            try await Task.sleep(for: .seconds(wait))
        }
    }
}
