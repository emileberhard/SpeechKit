import Foundation
import VoicePrints

nonisolated public struct OwnVoiceReference: Codable, Equatable, Sendable {
    let embedding: VoicePrint<SpeakerModel>?

    init(embedding: VoicePrint<SpeakerModel>) {
        self.embedding = embedding
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        embedding = try? container.decode(VoicePrint<SpeakerModel>.self, forKey: .embedding)
    }
}

nonisolated public struct OwnVoice: Sendable {
    private struct Lesson: Sendable {
        let store: VoiceProfileStore
        let recording: UUID
        let startedAt: Date
    }

    let embedding: VoicePrint<SpeakerModel>?
    private let lesson: Lesson?

    init(embedding: VoicePrint<SpeakerModel>?, store: VoiceProfileStore, recording: UUID, startedAt: Date) {
        self.embedding = embedding
        lesson = Lesson(store: store, recording: recording, startedAt: startedAt)
    }

    public init?(_ reference: OwnVoiceReference) {
        guard let embedding = reference.embedding else { return nil }
        self.embedding = embedding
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
