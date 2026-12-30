import Foundation
import Testing
@testable import SpeechKit

struct LLMRouterTests {
    @Test func rejectsOriginsAndKeysThatCannotBeSentSafely() {
        for origin in [
            "ftp://router.test",
            "https://user:secret@router.test",
            "https://router.test/v1",
            "https://router.test?key=value",
            "https://router.test#fragment",
        ] {
            #expect(throws: SpeechKitError.self) {
                try LLMRouter(origin: URL(string: origin)!, key: "llmr_test")
            }
        }
        for key in ["", "two words", "line\nbreak"] {
            #expect(throws: SpeechKitError.self) {
                try LLMRouter(origin: URL(string: "https://router.test")!, key: key)
            }
        }
    }

    @Test func refusesUpstreamsTheRouterDoesNotProxy() throws {
        let access = try SpeechProviderAccess.testRouter()
        #expect(throws: SpeechKitError.self) {
            try access.request(upstream: URL(string: "https://api.example.test/v1/audio")!)
        }
    }
}
