import Foundation
import OSLog

enum RealtimeServerEvent: Sendable, Equatable {
    case ready
    case transcription(RealtimeTranscriptionEvent)
    case terminated
}

protocol RealtimeEventDecoder: Sendable {
    mutating func decode(_ message: Data) throws -> [RealtimeServerEvent]
}

enum RealtimeSessionError: LocalizedError, Equatable {
    case alreadyConnected(provider: String)
    case notConnected(provider: String)
    case alreadyCommitted(provider: String)
    case server(message: String)

    var errorDescription: String? {
        switch self {
        case .alreadyConnected(let provider): "\(provider) session is already connected"
        case .notConnected(let provider): "\(provider) session is not connected"
        case .alreadyCommitted(let provider): "\(provider) session already ended with its final commit"
        case .server(let message): message
        }
    }
}

actor RealtimeWebSocketConnection {
    private struct Socket {
        let task: URLSessionWebSocketTask
        let events: AsyncThrowingStream<RealtimeTranscriptionEvent, Error>.Continuation
        let receiver: Task<Void, Never>
        let pinger: Task<Void, Never>?
        var decoder: any RealtimeEventDecoder
        var waiters: [CheckedContinuation<Void, Error>] = []
        var isReady = false

        mutating func markReady() {
            isReady = true
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }
    }

    private let provider: String
    private let logger = Logger(subsystem: "SpeechKit", category: "RealtimeSession")
    private let session: URLSession
    private let relay: SpeechRelay?
    private let pingInterval: Duration?
    private var socket: Socket?
    private var hasTerminated = false

    var isReady: Bool { socket?.isReady == true }

    init(provider: String, access: SpeechProviderAccess, pingInterval: Duration? = .seconds(20)) {
        self.provider = provider
        self.pingInterval = pingInterval
        session = SpeechKitURLSessionFactory.realtimeSession(for: access)
        relay = access.relay
    }

    func connect(
        _ request: URLRequest,
        decoder: some RealtimeEventDecoder
    ) throws -> AsyncThrowingStream<RealtimeTranscriptionEvent, Error> {
        guard socket == nil else { throw RealtimeSessionError.alreadyConnected(provider: provider) }

        let task = session.webSocketTask(with: request)
        let (stream, events) = AsyncThrowingStream<RealtimeTranscriptionEvent, Error>.makeStream()
        events.onTermination = { [weak self] reason in
            guard case .cancelled = reason else { return }
            Task { await self?.close(task, code: .normalClosure) }
        }

        hasTerminated = false
        socket = Socket(
            task: task,
            events: events,
            receiver: Task { await receiveEvents(from: task) },
            pinger: pingInterval.map { interval in
                Task { await ping(task, every: interval) }
            },
            decoder: decoder
        )
        task.resume()
        logger.info("Connecting \(self.provider, privacy: .public) session to \(Self.logDescription(for: request.url), privacy: .public)")
        return stream
    }

    func connect(
        _ request: URLRequest,
        decoder: some RealtimeEventDecoder,
        setup: some Encodable & Sendable
    ) async throws -> AsyncThrowingStream<RealtimeTranscriptionEvent, Error> {
        let stream = try connect(request, decoder: decoder)
        guard let task = socket?.task else { throw RealtimeSessionError.notConnected(provider: provider) }
        do {
            try await transmit(Self.message(setup), over: task)
        } catch {
            close(task, code: .goingAway)
            throw error
        }
        return stream
    }

    func send(_ payload: some Encodable & Sendable) async throws {
        try await sendWhenReady(Self.message(payload))
    }

    func send(audio: Data) async throws {
        try await sendWhenReady(.data(audio))
    }

    func waitUntilTerminated(timeout: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !hasTerminated && ContinuousClock.now < deadline {
            guard socket != nil else { throw RealtimeSessionError.notConnected(provider: provider) }
            try await Task.sleep(for: .milliseconds(10))
        }
        return hasTerminated
    }

    func disconnect() {
        guard let task = socket?.task else { return }
        close(task, code: .normalClosure)
    }

    private static func message(_ payload: some Encodable) throws -> URLSessionWebSocketTask.Message {
        .string(String(decoding: try JSONEncoder().encode(payload), as: UTF8.self))
    }

    private func sendWhenReady(_ message: URLSessionWebSocketTask.Message) async throws {
        if !isReady {
            guard socket != nil else { throw RealtimeSessionError.notConnected(provider: provider) }
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
                socket?.waiters.append(waiter)
            }
        }
        guard let task = socket?.task else { throw RealtimeSessionError.notConnected(provider: provider) }
        try await transmit(message, over: task)
    }

    private func transmit(_ message: URLSessionWebSocketTask.Message, over task: URLSessionWebSocketTask) async throws {
        do {
            try await task.send(message)
        } catch {
            throw transportError(error, task: task)
        }
    }

    private func close(
        _ task: URLSessionWebSocketTask,
        code: URLSessionWebSocketTask.CloseCode,
        error: (any Error)? = nil
    ) {
        guard socket?.task === task, let current = socket.take() else { return }
        current.receiver.cancel()
        current.pinger?.cancel()
        current.events.finish(throwing: error)
        task.cancel(with: code, reason: nil)
        for waiter in current.waiters {
            waiter.resume(throwing: error ?? RealtimeSessionError.notConnected(provider: provider))
        }
        logger.info("Disconnected \(self.provider, privacy: .public) session with code \(code.rawValue, privacy: .public)")
    }

    private func receiveEvents(from task: URLSessionWebSocketTask) async {
        do {
            while !Task.isCancelled {
                let message: URLSessionWebSocketTask.Message
                do {
                    message = try await task.receive()
                } catch {
                    throw transportError(error, task: task)
                }

                guard socket?.task === task else { return }
                for event in try socket?.decoder.decode(Self.data(from: message)) ?? [] {
                    switch event {
                    case .ready: socket?.markReady()
                    case .terminated: hasTerminated = true
                    case .transcription(let transcription): socket?.events.yield(transcription)
                    }
                }
            }
        } catch {
            guard socket?.task === task else { return }
            if error is CancellationError || hasTerminated {
                close(task, code: .normalClosure)
            } else {
                logger.error("\(self.provider, privacy: .public) receive loop failed: \(String(describing: error), privacy: .public)")
                close(task, code: .goingAway, error: error)
            }
        }
    }

    private func ping(_ task: URLSessionWebSocketTask, every interval: Duration) async {
        do {
            while !Task.isCancelled {
                try await Task.sleep(for: interval)
                try Task.checkCancellation()
                let (pong, reply) = AsyncThrowingStream<Void, Error>.makeStream()
                task.sendPing { reply.finish(throwing: $0) }
                for try await _ in pong {}
            }
        } catch is CancellationError {
            return
        } catch {
            guard socket?.task === task else { return }
            logger.error("\(self.provider, privacy: .public) websocket ping failed: \(String(describing: error), privacy: .public)")
            close(task, code: .goingAway, error: transportError(error, task: task))
        }
    }

    private static func data(from message: URLSessionWebSocketTask.Message) throws -> Data {
        switch message {
        case .data(let data): data
        case .string(let string): Data(string.utf8)
        @unknown default: throw SpeechKitError.invalidResponse
        }
    }

    private func transportError(_ error: Error, task: URLSessionWebSocketTask) -> Error {
        if error is CancellationError {
            return error
        }
        if let response = task.response as? HTTPURLResponse, response.statusCode != 101 {
            return relay?.rejection(in: response)
                ?? SpeechKitError.webSocketHandshakeFailed(statusCode: response.statusCode)
        }
        if task.closeCode != .invalid {
            let reason = task.closeReason.flatMap { String(data: $0, encoding: .utf8) }
            return relay?.rejection(closeReason: reason)
                ?? SpeechKitError.webSocketClosed(code: task.closeCode.rawValue, reason: reason)
        }
        return error
    }

    private static func logDescription(for url: URL?) -> String {
        guard let url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "unknown"
        }
        components.query = nil
        components.fragment = nil
        return components.string ?? "unknown"
    }
}
