import Foundation
import FoundationNetworking

extension URLSession {
    func upload(_ request: URLRequest, bodyBytes: Int, transport: SpeechRelayTransport?,
                finished: (@Sendable (Duration) -> Void)?) async throws -> (Data, URLResponse) {
        try await data(for: request)
    }
}
