import Foundation
import SpeechKit
import Synchronization
import Testing

@Suite(.serialized, .timeLimit(.minutes(1)))
final class ProviderHTTPTests: Sendable {
    private let history = Mutex<[URLRequest]>([])
    let transport = SpeechRelayTransport(configure: {
        $0.protocolClasses = [StubURLProtocol.self]
        $0.waitsForConnectivity = false
    })

    var requests: [URLRequest] { history.withLock { $0 } }

    func respond(_ reply: @escaping @Sendable (URLRequest, Int) throws -> (HTTPURLResponse, Data)) {
        StubURLProtocol.handler.withLock { handler in
            handler = { [weak self] request in
                guard let self else { throw CancellationError() }
                let attempt = history.withLock {
                    $0.append(request)
                    return $0.count
                }
                return try reply(request, attempt)
            }
        }
    }

    deinit {
        StubURLProtocol.handler.withLock { $0 = nil }
    }

    static func response(for request: URLRequest, statusCode: Int = 200, headers: [String: String] = [:], body: Data = Data()) -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!, body)
    }

    static func expectOnlyRouterCredential(_ request: URLRequest) {
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer llmr_test")
        for header in ["x-goog-api-key", "xi-api-key", "Ocp-Apim-Subscription-Key", "x-api-key"] {
            #expect(request.value(forHTTPHeaderField: header) == nil)
        }
        #expect(request.url?.query?.contains("key=") != true)
    }

    static func transcriptionRequest(
        fileExtension: String, languageHints: [String] = ["sv"],
        customVocabulary: [String] = ["Stockholm"], instructions: String? = nil
    ) throws -> TranscriptionRequest {
        TranscriptionRequest(
            audio: try TranscriptionAudio(
                data: Data([1, 2]), fileName: "recording.\(fileExtension)",
                mimeType: "audio/\(fileExtension)", fileExtension: fileExtension
            ),
            languageHints: languageHints, customVocabulary: customVocabulary, instructions: instructions
        )
    }

    func relayAccess(_ provider: String) throws -> SpeechProviderAccess {
        .relay(try SpeechRelay(baseURL: URL(string: "https://gateway.test:8787/speech/\(provider)")!,
                               bearerToken: "rc1.installation", transport: transport))
    }

    func routerAccess() throws -> SpeechProviderAccess {
        .router(try LLMRouter(origin: URL(string: "https://router.test")!, key: "llmr_test", transport: transport))
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    static let handler = Mutex<(@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let reply = Self.handler.withLock({ $0 }) else { throw URLError(.unsupportedURL) }
            let (response, data) = try reply(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

extension URLRequest {
    func bodyData() throws -> Data {
        if let httpBody { return httpBody }
        let input = try #require(httpBodyStream)
        input.open()
        defer { input.close() }
        var bytes = [UInt8](repeating: 0, count: 4_096)
        var body = Data()
        while true {
            let count = input.read(&bytes, maxLength: bytes.count)
            guard count >= 0 else { throw input.streamError ?? URLError(.cannotDecodeContentData) }
            if count == 0 { return body }
            body.append(contentsOf: bytes.prefix(count))
        }
    }
}
