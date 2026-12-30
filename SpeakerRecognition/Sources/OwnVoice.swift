import Foundation

nonisolated public struct OwnVoiceReference: Codable, Equatable, Sendable {
    let modelVersion: String
    let embedding: SpeakerEmbedding
}

nonisolated public struct OwnVoice: Sendable {
    private struct Lesson: Sendable {
        let store: VoiceProfileStore
        let recording: UUID
        let startedAt: Date
    }

    let embedding: SpeakerEmbedding?
    private let lesson: Lesson?

    init(embedding: SpeakerEmbedding?, store: VoiceProfileStore, recording: UUID, startedAt: Date) {
        self.embedding = embedding
        lesson = Lesson(store: store, recording: recording, startedAt: startedAt)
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
        guard let lesson, let embedding = recording.learningSample else { return }
        try await lesson.store.learn(VoiceSample(recording: lesson.recording, startedAt: lesson.startedAt, embedding: embedding))
    }
}
