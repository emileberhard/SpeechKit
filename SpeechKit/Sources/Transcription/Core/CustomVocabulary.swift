import Foundation

enum CustomVocabulary {
    static func normalized(_ vocabulary: [String]) -> [String] {
        vocabulary
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    static func promptSection(from vocabulary: [String]) -> String? {
        let terms = normalized(vocabulary)
        guard !terms.isEmpty else { return nil }

        let items = terms.map { "- \($0)" }.joined(separator: "\n")
        return "# Dictionary / Common Words\n\(items)"
    }
}

struct RealtimeKeytermLimits {
    let provider: String
    let count: Int
    let characters: Int

    func compatible(from vocabulary: [String]) -> [String] {
        Array(CustomVocabulary.normalized(vocabulary).filter { $0.count <= characters }.prefix(count))
    }

    func validated(_ keyterms: [String]) throws -> [String] {
        let terms = CustomVocabulary.normalized(keyterms)
        guard terms.count <= count else {
            throw SpeechKitError.invalidConfiguration("\(provider) realtime keyterms exceed \(count) items")
        }
        guard terms.allSatisfy({ $0.count <= characters }) else {
            throw SpeechKitError.invalidConfiguration("\(provider) realtime keyterm exceeds \(characters) characters")
        }
        return terms
    }
}
