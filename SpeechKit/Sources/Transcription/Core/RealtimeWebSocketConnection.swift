import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(OSLog)
import OSLog
#endif

enum RealtimeServerEvent: Sendable, Equatable {
    case ready
    case transcription(RealtimeTranscriptionEvent)
    case terminated
}

protocol RealtimeEventDecoder: Sendable {
    func decode(_ message: Data) throws -> [RealtimeServerEvent]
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


actor RealtimeWebSocketConnection<Event: Sendable> {
    typealias EventDecoder = @Sendable (Data) throws -> Event?
    typealias EventPredicate = @Sendable (Event) -> Bool
    typealias InvalidMessageErrorBuilder = @Sendable (String) -> any Error & Sendable

    private let providerName: String
    private let logger: Logger
    private let session: URLSession
    private let relay: SpeechRelay?
    private let decodeEvent: EventDecoder
    private let isReadyEvent: EventPredicate
    private let isTerminalEvent: EventPredicate?
    private let alreadyConnectedError: any Error & Sendable
    private let notConnectedError: any Error & Sendable
    private let invalidMessageError: InvalidMessageErrorBuilder
    private let pingInterval: Duration?

    private struct Socket {
        let task: RealtimeWebSocketTask
        let events: AsyncThrowingStream<Event, Error>.Continuation
        let receiver: Task<Void, Never>
        let pinger: Task<Void, Never>?
        var waiters: [CheckedContinuation<Void, Error>] = []
        var isReady = false

        mutating func markReady() {
            isReady = true
            for waiter in waiters { waiter.resume() }
            waiters.removeAll()
        }
    }

    private var socket: Socket?
    private var hasTerminated = false

    var isReady: Bool { socket?.isReady == true }

    init(
        providerName: String,
        logger: Logger,
        session: URLSession,
        relay: SpeechRelay?,
        decodeEvent: @escaping EventDecoder,
        isReadyEvent: @escaping EventPredicate,
        isTerminalEvent: EventPredicate? = nil,
        alreadyConnectedError: any Error & Sendable,
        notConnectedError: any Error & Sendable,
        invalidMessageError: @escaping InvalidMessageErrorBuilder,
        pingInterval: Duration? = .seconds(20)
    ) {
        self.providerName = providerName
        self.logger = logger
        self.session = session
        self.relay = relay
        self.decodeEvent = decodeEvent
        self.isReadyEvent = isReadyEvent
        self.isTerminalEvent = isTerminalEvent
        self.alreadyConnectedError = alreadyConnectedError
        self.notConnectedError = notConnectedError
        self.invalidMessageError = invalidMessageError
        self.pingInterval = pingInterval
    }

    func connect(request: URLRequest, initialMessage: String? = nil) async throws -> AsyncThrowingStream<Event, Error> {
        try Task.checkCancellation()
        guard socket == nil else { throw alreadyConnectedError }

        let task = session.startWebSocket(with: request)
        let (stream, events) = AsyncThrowingStream<Event, Error>.makeStream()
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
            }
        )
        logger.info("Connecting \(self.providerName, privacy: .public) session to \(Self.logDescription(for: request.url), privacy: .public)")
        if let initialMessage {
            do {
                try await closingWhenCancelled { try await $0.send(initialMessage) }
            } catch {
                close(task, code: .goingAway)
                throw error
            }
        }
        return stream
    }

    func closingWhenCancelled(
        _ operation: @Sendable (isolated RealtimeWebSocketConnection) async throws -> Void
    ) async throws {
        guard let task = socket?.task else { throw notConnectedError }
        do {
            try await withTaskCancellationHandler {
                try Task.checkCancellation()
                try await operation(self)
            } onCancel: {
                Task { await close(task, code: .goingAway) }
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()
    }

    func waitUntilReady() async throws {
        if isReady { return }
        guard socket != nil else { throw notConnectedError }
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
            socket?.waiters.append(waiter)
        }
    }

    nonisolated func encodeMessage(_ payload: some Encodable) throws -> String {
        let data = try JSONEncoder().encode(payload)
        guard let message = String(data: data, encoding: .utf8) else {
            throw invalidMessageError("Encoded payload was not valid UTF-8")
        }
        return message
    }

    func send(_ message: String) async throws {
        try await send(.string(message))
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try Task.checkCancellation()
        guard let task = socket?.task else { throw notConnectedError }
        do {
            try await task.send(message)
        } catch {
            throw transportError(error, task: task)
        }
    }

    func waitUntilTerminal(timeout: Duration) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !hasTerminated && ContinuousClock.now < deadline {
            guard socket != nil else { throw notConnectedError }
            try await Task.sleep(for: .milliseconds(10))
        }
        return hasTerminated
    }

    func disconnect(code: URLSessionWebSocketTask.CloseCode = .normalClosure) {
        guard let task = socket?.task else { return }
        close(task, code: code)
    }

    private func close(
        _ task: RealtimeWebSocketTask,
        code: URLSessionWebSocketTask.CloseCode,
        error: (any Error)? = nil
    ) {
        guard socket?.task === task, let current = socket.take() else { return }
        current.receiver.cancel()
        current.pinger?.cancel()
        current.events.finish(throwing: error)
        task.cancel(with: code, reason: nil)
        for waiter in current.waiters {
            waiter.resume(throwing: error ?? notConnectedError)
        }
        logger.info("Disconnected \(self.providerName, privacy: .public) session with code \(code.rawValue, privacy: .public)")
    }

    private func receiveEvents(from task: RealtimeWebSocketTask) async {
        do {
            while !Task.isCancelled {
                let message: URLSessionWebSocketTask.Message
                do {
                    message = try await task.receive()
                } catch {
                    throw transportError(error, task: task)
                }

                guard let current = socket, current.task === task else { return }
                guard let event = try decodeEvent(messageData(from: message)) else { continue }
                if isReadyEvent(event) { socket?.markReady() }
                if isTerminalEvent?(event) == true { hasTerminated = true }
                current.events.yield(event)
            }
        } catch {
            guard socket?.task === task else { return }
            if error is CancellationError || hasTerminated {
                close(task, code: .normalClosure)
            } else {
                logger.error("\(self.providerName, privacy: .public) receive loop failed: \(String(describing: error), privacy: .public)")
                close(task, code: .goingAway, error: error)
            }
        }
    }

    private func ping(_ task: RealtimeWebSocketTask, every interval: Duration) async {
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
            logger.error("\(self.providerName, privacy: .public) websocket ping failed: \(String(describing: error), privacy: .public)")
            close(task, code: .goingAway, error: transportError(error, task: task))
        }
    }

    private func messageData(from message: URLSessionWebSocketTask.Message) throws -> Data {
        switch message {
        case .data(let data):
            return data
        case .string(let string):
            return Data(string.utf8)
        @unknown default:
            throw invalidMessageError("Unsupported websocket message type")
        }
    }

    private nonisolated func transportError(_ error: Error, task: RealtimeWebSocketTask) -> Error {
        if error is CancellationError {
            return error
        }
        if let response = task.response as? HTTPURLResponse, response.statusCode != 101 {
            return relay?.rejection(in: response)
                ?? SpeechKitError.webSocketHandshakeFailed(statusCode: response.statusCode)
        }
        if let (code, reason) = task.closure {
            return relay?.rejection(closeReason: reason)
                ?? SpeechKitError.webSocketClosed(code: code, reason: reason)
        }
        return error
    }

    private nonisolated static func logDescription(for url: URL?) -> String {
        guard let url,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "unknown"
        }

        components.query = nil
        components.fragment = nil
        return components.string ?? "unknown"
    }
}

extension RealtimeWebSocketConnection where Event == [RealtimeServerEvent] {
    init(provider: String, access: SpeechProviderAccess, decoder: some RealtimeEventDecoder, pingInterval: Duration?) {
        self.init(
            providerName: provider,
            logger: Logger(subsystem: "SpeechKit", category: "RealtimeSession"),
            session: SpeechKitURLSessionFactory.realtimeSession(for: access),
            relay: access.relay,
            decodeEvent: { try decoder.decode($0) },
            isReadyEvent: { $0.contains(.ready) },
            isTerminalEvent: { $0.contains(.terminated) },
            alreadyConnectedError: RealtimeSessionError.alreadyConnected(provider: provider),
            notConnectedError: RealtimeSessionError.notConnected(provider: provider),
            invalidMessageError: { _ in SpeechKitError.invalidResponse },
            pingInterval: pingInterval
        )
    }

    func transcription(_ request: URLRequest) async throws -> AsyncThrowingStream<RealtimeTranscriptionEvent, Error> {
        try await connect(request: request).realtimeTranscriptionEvents { events in
            events.compactMap { event in
                guard case .transcription(let value) = event else { return nil }
                return value
            }
        }
    }

    func sendWhenReady(_ payload: some Encodable & Sendable) async throws {
        try await waitUntilReady()
        try await send(encodeMessage(payload))
    }
}
