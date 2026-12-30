import Foundation
import Testing
import VoicePrints

private enum Model: VoicePrintModel {
    static let version = "test"
}

@Suite struct VoicePrintTests {
    private let across = VoicePrint<Model>(normalizing: [3, 4])
    private let along = VoicePrint<Model>(normalizing: [2, 0])

    @Test func aPrintHasUnitLengthSoSimilarityIsItsCosine() {
        #expect(across.values == [0.6, 0.8])
        #expect(across.similarity(to: along) == 0.6)
        #expect(VoicePrint<Model>(normalizing: [0, 0]).values == [0, 0])
    }

    @Test func theMeanFollowsTheWeights() throws {
        let upwards = VoicePrint<Model>(normalizing: [0, 1])
        #expect(try #require(VoicePrint.mean(of: [along, upwards], weights: [3, 4])) == across)
        #expect(try #require(VoicePrint.mean(of: [along, upwards])).similarity(to: along) > 0.7)
        #expect(VoicePrint<Model>.mean(of: []) == nil)
    }

    @Test func theStoredFormNamesItsModel() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let stored = try encoder.encode(along)
        #expect(String(decoding: stored, as: UTF8.self) == #"{"model":"test","values":[1,0]}"#)
        #expect(try JSONDecoder().decode(VoicePrint<Model>.self, from: stored) == along)
    }

    @Test func aPrintFromAnotherModelIsNotRead() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(VoicePrint<Model>.self, from: Data(#"{"model":"other","values":[1,0]}"#.utf8))
        }
    }

    @Test func printsStoredBeforeTheyNamedTheirModelStayReadable() throws {
        #expect(try JSONDecoder().decode(VoicePrint<Model>.self, from: Data(#"{"values":[1,0]}"#.utf8)) == along)
    }
}
