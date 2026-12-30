import Foundation
import FoundationNetworking
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket
import Synchronization

extension URLSession {
    func startWebSocket(with request: URLRequest) -> RealtimeWebSocketTask {
        let task = RealtimeWebSocketTask()
        task.connect(request, timeout: .milliseconds(Int64(configuration.timeoutIntervalForRequest * 1_000)))
        return task
    }
}

final class RealtimeWebSocketTask: Sendable {
    typealias Message = URLSessionWebSocketTask.Message
    typealias CloseCode = URLSessionWebSocketTask.CloseCode

    static let maximumMessageSize = 1 << 20
    private static let closingTime = TimeAmount.seconds(2)
    private static let trust = Result { try NIOSSLContext(configuration: .makeClientConfiguration()) }

    private struct State {
        var channel: (any Channel)?
        var isOpen = false
        var senders: [CheckedContinuation<any Channel, any Error>] = []
        var messages: [Message] = []
        var receiver: CheckedContinuation<Message, any Error>?
        var pongs: [@Sendable ((any Error)?) -> Void] = []
        var response: HTTPURLResponse?
        var closure: (code: Int, reason: String?)?
        var failure: (any Error)?
    }

    private let state = Mutex(State())

    var response: URLResponse? { state.withLock { $0.response } }
    var closure: (code: Int, reason: String?)? { state.withLock { $0.closure } }

    fileprivate func connect(_ request: URLRequest, timeout: TimeAmount) {
        guard let url = request.url, let host = url.host(), let scheme = url.scheme?.lowercased(),
              scheme == "ws" || scheme == "wss" else { return end(with: URLError(.badURL)) }
        let isSecure = scheme == "wss"
        let port = url.port ?? (isSecure ? 443 : 80)
        let head = Self.handshake(request, url: url, host: host)
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let deadline = loop.scheduleTask(in: timeout) { self.end(with: URLError(.timedOut)) }
        ClientBootstrap(group: loop)
            .connectTimeout(timeout)
            .connect(host: host, port: port)
            .flatMapThrowing { channel in
                try self.hold(channel)
                let pipeline = channel.pipeline.syncOperations
                if isSecure {
                    let name = (try? SocketAddress(ipAddress: host, port: port)) == nil ? host : nil
                    try pipeline.addHandler(NIOSSLClientHandler(context: Self.trust.get(), serverHostname: name))
                }
                return try pipeline.configureUpgradableHTTPClientPipeline(configuration: self.upgrade(head, url: url))
            }
            .flatMap { $0 }
            .whenComplete { result in
                switch result {
                case .success(true):
                    deadline.cancel()
                    self.open()
                case .success(false): break
                case .failure(let error): self.end(with: error)
                }
            }
    }

    func send(_ message: Message) async throws {
        let frame = switch message {
        case .string(let text): WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: ByteBuffer(string: text))
        case .data(let data): WebSocketFrame(fin: true, opcode: .binary, maskKey: .random(), data: ByteBuffer(bytes: data))
        @unknown default: throw SpeechKitError.invalidRequest("Unsupported websocket message type")
        }
        let channel = try await opened()
        try Task.checkCancellation()
        try await channel.writeAndFlush(frame)
    }

    func receive() async throws -> Message {
        try await withCheckedThrowingContinuation { continuation in
            let ready: Result<Message, any Error>? = state.withLock { state in
                if !state.messages.isEmpty { return .success(state.messages.removeFirst()) }
                if let failure = state.failure { return .failure(failure) }
                precondition(state.receiver == nil, "One caller receives at a time")
                state.receiver = continuation
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable ((any Error)?) -> Void) {
        let channel: (any Channel)? = state.withLock { state in
            guard state.isOpen, state.failure == nil else { return nil }
            state.pongs.append(pongReceiveHandler)
            return state.channel
        }
        guard let channel else { return pongReceiveHandler(nil) }
        channel.writeAndFlush(WebSocketFrame(fin: true, opcode: .ping, maskKey: .random(), data: ByteBuffer()), promise: nil)
    }

    func cancel(with code: CloseCode, reason: Data?) {
        let channel: (any Channel)? = state.withLock { state in
            guard state.failure == nil else { return nil }
            state.messages = []
            return state.isOpen ? state.channel : nil
        }
        guard finish(with: CancellationError()) else { return }
        guard let channel else { return close() }
        var data = ByteBuffer()
        data.write(webSocketErrorCode: WebSocketErrorCode(codeNumber: code.rawValue))
        if let reason { data.writeBytes(reason) }
        let frame = WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: .random(), data: data)
        channel.writeAndFlush(frame, promise: nil)
        channel.eventLoop.scheduleTask(in: Self.closingTime) { channel.close(promise: nil) }
    }

    private func opened() async throws -> any Channel {
        try await withCheckedThrowingContinuation { continuation in
            let ready: Result<any Channel, any Error>? = state.withLock { state in
                if let failure = state.failure { return .failure(failure) }
                if state.isOpen, let channel = state.channel { return .success(channel) }
                state.senders.append(continuation)
                return nil
            }
            if let ready { continuation.resume(with: ready) }
        }
    }

    private func hold(_ channel: any Channel) throws {
        let failure = state.withLock { state in
            state.channel = channel
            return state.failure
        }
        guard let failure else { return }
        channel.close(promise: nil)
        throw failure
    }

    private func open() {
        let (channel, senders) = state.withLock { state in
            state.isOpen = state.failure == nil
            defer { state.senders = [] }
            return (state.channel, state.senders)
        }
        guard let channel else { return }
        for sender in senders { sender.resume(returning: channel) }
    }

    private func end(with error: any Error) {
        finish(with: error)
        close()
    }

    private func close() {
        state.withLock { $0.channel }?.close(promise: nil)
    }

    @discardableResult
    private func finish(with error: any Error) -> Bool {
        let waiting = state.withLock { state -> State? in
            guard state.failure == nil else { return nil }
            defer {
                state.failure = error
                state.senders = []
                state.receiver = nil
                state.pongs = []
            }
            return state
        }
        guard let waiting else { return false }
        for sender in waiting.senders { sender.resume(throwing: error) }
        waiting.receiver?.resume(throwing: error)
        for pong in waiting.pongs { pong(nil) }
        return true
    }

    private static func handshake(_ request: URLRequest, url: URL, host: String) -> HTTPRequestHead {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let path = components.map { $0.percentEncodedPath }.flatMap { $0.isEmpty ? nil : $0 } ?? "/"
        let query = components?.percentEncodedQuery.map { "?\($0)" } ?? ""
        let name = host.contains(":") ? "[\(host)]" : host
        var headers = HTTPHeaders([("Host", url.port.map { "\(name):\($0)" } ?? name)])
        for (name, value) in request.allHTTPHeaderFields ?? [:] { headers.replaceOrAdd(name: name, value: value) }
        return HTTPRequestHead(version: .http1_1, method: .GET, uri: path + query, headers: headers)
    }

    private func upgrade(_ head: HTTPRequestHead, url: URL) -> NIOUpgradableHTTPClientPipelineConfiguration<Bool> {
        let upgrader = NIOTypedWebSocketClientUpgrader<Bool>(maxFrameSize: Self.maximumMessageSize) { channel, _ in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandlers(
                    NIOWebSocketFrameAggregator(
                        minNonFinalFragmentSize: 0,
                        maxAccumulatedFrameCount: .max,
                        maxAccumulatedFrameSize: Self.maximumMessageSize
                    ),
                    RealtimeWebSocketFrames(task: self)
                )
                return true
            }
        }
        var configuration = NIOUpgradableHTTPClientPipelineConfiguration(
            upgradeConfiguration: NIOTypedHTTPClientUpgradeConfiguration(
                upgradeRequestHead: head,
                upgraders: [upgrader],
                notUpgradingCompletionHandler: { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try channel.pipeline.syncOperations.addHandler(RefusedWebSocketUpgrade(task: self, url: url))
                        return false
                    }
                }
            )
        )
        configuration.leftOverBytesStrategy = .forwardBytes
        return configuration
    }

    fileprivate func refused(_ head: HTTPResponseHead, url: URL) {
        let fields = Dictionary(head.headers.map { ($0.name, $0.value) }) { "\($0), \($1)" }
        state.withLock {
            $0.response = HTTPURLResponse(
                url: url, statusCode: Int(head.status.code), httpVersion: "HTTP/1.1", headerFields: fields
            )
        }
        end(with: URLError(.badServerResponse))
    }

    fileprivate func received(_ message: Message) {
        let receiver = state.withLock { state -> CheckedContinuation<Message, any Error>? in
            guard state.failure == nil else { return nil }
            guard let receiver = state.receiver.take() else {
                state.messages.append(message)
                return nil
            }
            return receiver
        }
        receiver?.resume(returning: message)
    }

    fileprivate func ponged() {
        let pong = state.withLock { $0.pongs.isEmpty ? nil : $0.pongs.removeFirst() }
        pong?(nil)
    }

    fileprivate func closed(code: Int, reason: String?) {
        state.withLock { state in
            if state.failure == nil { state.closure = (code, reason) }
        }
        finish(with: URLError(.networkConnectionLost))
    }

    fileprivate func lost(_ error: any Error) {
        end(with: error)
    }
}

private final class RealtimeWebSocketFrames: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private static let noStatusReceived = 1005
    private let task: RealtimeWebSocketTask

    init(task: RealtimeWebSocketTask) {
        self.task = task
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        var payload = frame.unmaskedData
        switch frame.opcode {
        case .text:
            guard let text = payload.readUTF8ValidatedText() else {
                return task.lost(URLError(.cannotDecodeContentData))
            }
            task.received(.string(text))
        case .binary:
            task.received(.data(Data(payload.readableBytesView)))
        case .ping:
            context.writeAndFlush(wrapOutboundOut(.init(fin: true, opcode: .pong, maskKey: .random(), data: payload)), promise: nil)
        case .pong:
            task.ponged()
        case .connectionClose:
            let code = payload.readWebSocketErrorCode()
            task.closed(code: code.map { Int(UInt16(webSocketErrorCode: $0)) } ?? Self.noStatusReceived,
                        reason: payload.readUTF8ValidatedText())
            var reply = ByteBuffer()
            if let code { reply.write(webSocketErrorCode: code) }
            context.writeAndFlush(wrapOutboundOut(.init(fin: true, opcode: .connectionClose, maskKey: .random(), data: reply)), promise: nil)
            context.close(promise: nil)
        default:
            break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        task.lost(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        task.lost(URLError(.networkConnectionLost))
    }
}

private final class RefusedWebSocketUpgrade: ChannelInboundHandler {
    typealias InboundIn = HTTPClientResponsePart

    private let task: RealtimeWebSocketTask
    private let url: URL

    init(task: RealtimeWebSocketTask, url: URL) {
        self.task = task
        self.url = url
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .head(let head) = unwrapInboundIn(data) else { return }
        task.refused(head, url: url)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        task.lost(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        task.lost(URLError(.networkConnectionLost))
    }
}

private extension ByteBuffer {
    mutating func readUTF8ValidatedText() -> String? {
        String(bytes: readBytes(length: readableBytes) ?? [], encoding: .utf8)
    }
}
