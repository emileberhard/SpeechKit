import Foundation
import Testing
import VoicePrints

private enum Model: VoicePrintModel {
    static let version = "test"
    static let dimension = 2
}

@Suite struct VoicePrintTests {
    private let across: VoicePrint<Model>
    private let along: VoicePrint<Model>

    init() throws {
        across = try #require(VoicePrint(normalizing: [3, 4]))
        along = try #require(VoicePrint(normalizing: [2, 0]))
    }

    @Test func aPrintHasUnitLengthSoSimilarityIsItsCosine() {
        #expect(across.values == [0.6, 0.8])
        #expect(across.similarity(to: along) == 0.6)
    }

    @Test(arguments: [[], [1], [1, 0, 0], [0, 0], [.nan, 1], [.infinity, 1]] as [[Float]])
    func valuesThatAreNoVoiceMakeNoPrint(_ values: [Float]) {
        #expect(VoicePrint<Model>(normalizing: values) == nil)
    }

    @Test func theMeanFollowsTheWeights() throws {
        let upwards = try #require(VoicePrint<Model>(normalizing: [0, 1]))
        #expect(VoicePrint.mean(of: [along, upwards], weights: [3, 4]) == across)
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

    @Test(arguments: [
        #"{"model":"other","values":[1,0]}"#,
        #"{"model":null,"values":[1,0]}"#,
        #"{"values":[1,0]}"#,
        #"{"model":"test","values":[1]}"#,
        #"{"model":"test","values":[3,4]}"#,
    ])
    func aStoredFormWithoutThisModelsVoiceIsNotRead(_ stored: String) {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(VoicePrint<Model>.self, from: Data(stored.utf8))
        }
    }
}
