import Foundation
import Synchronization
#if canImport(CryptoKit)
import CryptoKit
#endif

final class TestServer: Sendable {
    struct Connection: Sendable {
        fileprivate let descriptor: Int32

        func readRequest() -> String {
            var bytes = [UInt8]()
            while let received = read() {
                bytes += received
                let text = String(decoding: bytes, as: UTF8.self)
                guard let head = text.range(of: "\r\n\r\n") else { continue }
                let length = text[..<head.lowerBound].split(separator: "\r\n")
                    .first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                if text[head.upperBound...].utf8.count >= length { return text }
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        func read() -> [UInt8]? {
            var buffer = [UInt8](repeating: 0, count: 65_536)
            let count = recv(descriptor, &buffer, buffer.count, 0)
            return count > 0 ? Array(buffer.prefix(count)) : nil
        }

        func readText() -> String? {
            while let head = read(exactly: 2) {
                var length = Int(head[1] & 0x7F)
                if length > 125 {
                    guard let size = read(exactly: length == 126 ? 2 : 8) else { return nil }
                    length = size.reduce(0) { $0 << 8 | Int($1) }
                }
                guard let mask = read(exactly: 4), let payload = read(exactly: length) else { return nil }
                guard head[0] & 0xF == 1 else { continue }
                return String(decoding: payload.enumerated().map { $1 ^ mask[$0 % 4] }, as: UTF8.self)
            }
            return nil
        }

        private func read(exactly count: Int) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: count)
            return count == 0 || recv(descriptor, &bytes, count, Int32(MSG_WAITALL)) == count ? bytes : nil
        }

        func readUntilClosed() {
            while read() != nil {}
        }

        func write(_ data: Data) {
            data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = send(descriptor, bytes.baseAddress! + offset, bytes.count - offset, 0)
                    guard count > 0 else { return }
                    offset += count
                }
            }
        }

        func pause() {
            usleep(50_000)
        }
    }

    let port: UInt16
    private let isStopped = Mutex(false)
    private let ended = DispatchSemaphore(value: 0)

    init(serve: @escaping @Sendable (Connection) -> Void) throws {
        #if os(Linux)
        let stream = Int32(SOCK_STREAM.rawValue)
        #else
        let stream = SOCK_STREAM
        #endif
        let listener = socket(AF_INET, stream, 0)
        guard listener >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ready = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, length) == 0 && listen(listener, 8) == 0 && getsockname(listener, $0, &length) == 0
            }
        }
        guard ready else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread {
            while !self.isStopped.withLock({ $0 }) {
                var waiting = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
                guard poll(&waiting, 1, 5) == 1 else { continue }
                let descriptor = accept(listener, nil, nil)
                guard descriptor >= 0 else { continue }
                #if !os(Linux)
                var on: Int32 = 1
                setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
                #endif
                Thread.detachNewThread {
                    serve(Connection(descriptor: descriptor))
                    close(descriptor)
                }
            }
            close(listener)
            self.ended.signal()
        }
    }

    func stop() {
        isStopped.withLock { $0 = true }
        ended.wait()
    }
}

enum WebSocketBytes {
    static func upgrade(for request: String) -> Data {
        let key = request
            .components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix("sec-websocket-key:") }?
            .split(separator: ":", maxSplits: 1)
            .last?
            .trimmingCharacters(in: .whitespaces) ?? ""
        let accept = sha1(Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)).base64EncodedString()
        return Data(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n".utf8
        )
    }

    static func text(_ payload: Data, opcode: UInt8 = 1, isFinal: Bool = true) -> Data {
        let length = payload.count < 126
            ? [UInt8(payload.count)]
            : [127] + withUnsafeBytes(of: UInt64(payload.count).bigEndian, Array.init)
        return Data([(isFinal ? 0x80 : 0) | opcode] + length) + payload
    }

    static func text(_ text: String) -> Data {
        self.text(Data(text.utf8))
    }

    static func close(code: UInt16, reason: String) -> Data {
        text(Data([UInt8(code >> 8), UInt8(code & 0xFF)]) + Data(reason.utf8), opcode: 8)
    }

    private static func sha1(_ message: Data) -> Data {
        #if canImport(CryptoKit)
        Data(Insecure.SHA1.hash(data: message))
        #else
        var state: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
        var bytes = [UInt8](message) + [0x80]
        while bytes.count % 64 != 56 { bytes.append(0) }
        bytes += withUnsafeBytes(of: UInt64(message.count * 8).bigEndian, Array.init)
        func rotated(_ value: UInt32, _ count: UInt32) -> UInt32 { value << count | value >> (32 - count) }
        for block in stride(from: 0, to: bytes.count, by: 64) {
            var words = (0..<16).map { word in (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(bytes[block + word * 4 + $1]) } }
            for index in 16..<80 {
                words.append(rotated(words[index - 3] ^ words[index - 8] ^ words[index - 14] ^ words[index - 16], 1))
            }
            var (a, b, c, d, e) = (state[0], state[1], state[2], state[3], state[4])
            for (index, word) in words.enumerated() {
                let (mix, constant): (UInt32, UInt32) = switch index {
                case ..<20: (b & c | ~b & d, 0x5A827999)
                case ..<40: (b ^ c ^ d, 0x6ED9EBA1)
                case ..<60: (b & c | b & d | c & d, 0x8F1BBCDC)
                default: (b ^ c ^ d, 0xCA62C1D6)
                }
                (a, b, c, d, e) = (rotated(a, 5) &+ mix &+ e &+ constant &+ word, a, rotated(b, 30), c, d)
            }
            state = zip(state, [a, b, c, d, e]).map { $0 &+ $1 }
        }
        return Data(state.flatMap { withUnsafeBytes(of: $0.bigEndian, Array.init) })
        #endif
    }
}
