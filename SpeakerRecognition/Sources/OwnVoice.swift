import Foundation

nonisolated public struct OwnVoiceReference: Codable, Equatable, Sendable {
    let modelVersion: String
    let embedding: SpeakerEmbedding
}

nonisolated public struct OwnVoice: Sendable {
    private struct Lesson: Sendable {
        let store: VoiceProfileStore
        let startedAt: Date
    }

    let embedding: SpeakerEmbedding?
    private let lesson: Lesson?

    init(embedding: SpeakerEmbedding?, store: VoiceProfileStore, startedAt: Date) {
        self.embedding = embedding
        lesson = Lesson(store: store, startedAt: startedAt)
    }

    public init?(_ reference: OwnVoiceReference) {
        guard reference.modelVersion == SpeakerEmbedder.modelVersion else { return nil }
        embedding = reference.embedding
        lesson = nil
    }

    public var isTrusted: Bool { embedding != nil }

    var canLearn: Bool { lesson != nil }

    var isCurrent: Bool { lesson.map { $0.store.isCurrent(startedAt: $0.startedAt) } ?? true }

    @concurrent func learn(from recording: VoiceRecording) async throws {
        guard let lesson, let sample = recording.learningSample else { return }
        try await lesson.store.learn(sample, startedAt: lesson.startedAt)
    }
}
