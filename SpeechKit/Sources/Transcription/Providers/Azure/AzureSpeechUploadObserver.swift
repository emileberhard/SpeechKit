import Foundation
import Synchronization

extension URLSession {
    func upload(_ request: URLRequest, bodyBytes: Int, transport: SpeechRelayTransport?, responseTimeout: Duration,
                finished: (@Sendable (Duration) -> Void)?) async throws -> (Data, URLResponse) {
        let observer = AzureSpeechUploadObserver(bodyBytes: bodyBytes, transport: transport, completed: finished,
                                                 responseTimeout: responseTimeout)
        defer { observer.stop() }
        do {
            return try await data(for: request, delegate: observer)
        } catch {
            throw observer.failure ?? error
        }
    }
}

final class AzureSpeechUploadObserver: NSObject, URLSessionTaskDelegate, Sendable {
    private let started = ContinuousClock.now
    private let completed: (@Sendable (Duration) -> Void)?
    private let transport: SpeechRelayTransport?
    private let bodyBytes: Int
    private let stallTimeout: Duration
    private let responseTimeout: Duration
    private let progress = Mutex<SpeechUploadWatchdog?>(nil)

    init(bodyBytes: Int, transport: SpeechRelayTransport?, completed: (@Sendable (Duration) -> Void)?,
         stallTimeout: Duration = .seconds(8), responseTimeout: Duration = .seconds(30)) {
        self.bodyBytes = bodyBytes
        self.transport = transport
        self.completed = completed
        self.stallTimeout = stallTimeout
        self.responseTimeout = responseTimeout
    }

    var failure: (any Error)? { progress.withLock { $0 }?.failure }

    func stop() {
        let watchdog = progress.withLock { progress in
            let watchdog = progress
            progress = nil
            return watchdog
        }
        watchdog?.stop()
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let watchdog = SpeechUploadWatchdog(stallTimeout: stallTimeout, responseTimeout: responseTimeout) { _ in task.cancel() }
        watchdog.offer(bodyBytes)
        watchdog.finishBody()
        progress.withLock { $0 = watchdog }
        watchdog.start()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        progress.withLock { $0 }?.sent(totalBytesSent)
        if totalBytesSent >= bodyBytes, totalBytesSent - bytesSent < bodyBytes {
            completed?(started.duration(to: .now))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge)
        async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        transport?.answer(challenge) ?? (.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        SpeechUploadMetrics.log(task: task, metrics: metrics, transport: transport)
    }
}
