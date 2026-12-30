import Foundation

typealias RealtimeWebSocketTask = URLSessionWebSocketTask

extension URLSession {
    func startWebSocket(with request: URLRequest) -> RealtimeWebSocketTask {
        let task = webSocketTask(with: request)
        task.resume()
        return task
    }
}

extension URLSessionWebSocketTask {
    var closure: (code: Int, reason: String?)? {
        guard closeCode != .invalid else { return nil }
        return (closeCode.rawValue, closeReason.flatMap { String(data: $0, encoding: .utf8) })
    }
}
