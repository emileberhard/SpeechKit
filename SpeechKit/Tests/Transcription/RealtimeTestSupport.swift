import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import SpeechKit

func jsonObject(_ payload: some Encodable) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any])
}

extension RealtimeEventDecoder {
    mutating func decode(json: String) throws -> [RealtimeServerEvent] {
        try decode(Data(json.utf8))
    }
}

extension [RealtimeServerEvent] {
    static func committed(_ texts: String...) -> Self {
        texts.map { .transcription(.committedTranscript($0)) }
    }

    static func finalized(_ texts: String...) -> Self {
        texts.map { .transcription(.committedTranscript($0)) } + [.transcription(.finalizationCompleted)]
    }
}

extension URLRequest {
    var queryItems: [URLQueryItem] {
        url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
    }

    func queryValue(_ name: String) -> String? {
        queryItems.first { $0.name == name }?.value
    }
}

extension SpeechProviderAccess {
    static func testRouter() throws -> SpeechProviderAccess {
        .router(try LLMRouter(origin: URL(string: "https://router.test")!, key: "llmr_test"))
    }
}
