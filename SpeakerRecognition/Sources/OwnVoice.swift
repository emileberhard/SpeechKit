import Foundation
import VoicePrints

nonisolated public struct OwnVoiceReference: Codable, Equatable, Sendable {
    let modelVersion: String
    let embedding: VoicePrint<SpeakerModel>?

    init(modelVersion: String, embedding: VoicePrint<SpeakerModel>) {
        self.modelVersion = modelVersion
        self.embedding = embedding
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        modelVersion = try container.decode(String.self, forKey: .modelVersion)
        embedding = modelVersion == SpeakerModel.version
            ? try container.decode(VoicePrint<SpeakerModel>.self, forKey: .embedding) : nil
    }
}

nonisolated public struct OwnVoice: Sendable {
    private struct Lesson: Sendable {
        let store: VoiceProfileStore
        let startedAt: Date
    }

    let embedding: VoicePrint<SpeakerModel>?
    private let lesson: Lesson?

    init(embedding: VoicePrint<SpeakerModel>?, store: VoiceProfileStore, startedAt: Date) {
        self.embedding = embedding
        lesson = Lesson(store: store, startedAt: startedAt)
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
        guard let lesson, let sample = recording.learningSample else { return }
        try await lesson.store.learn(sample, startedAt: lesson.startedAt)
    }
}
