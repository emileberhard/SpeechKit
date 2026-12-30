public struct ProgressiveTranscriptionRequest: Sendable {
    public let languageHints: [String]
    public let customVocabulary: [String]
    public let instructions: String?

    public init(
        languageHints: [String] = [],
        customVocabulary: [String] = [],
        instructions: String? = nil
    ) {
        self.languageHints = languageHints
        self.customVocabulary = customVocabulary
        self.instructions = instructions
    }
}
