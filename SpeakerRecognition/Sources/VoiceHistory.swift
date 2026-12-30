import Foundation
import VoicePrints

nonisolated public struct VoiceHistoryRecording: Sendable {
    private static let longest: TimeInterval = 120

    let id: UUID
    let startedAt: Date
    let isEligible: Bool
    let pcm16: @Sendable () async throws -> Data

    public init(id: UUID, startedAt: Date, finishedAt: Date, transcripts: [String], linesAreSpeakerTurns: Bool,
                pcm16: @escaping @Sendable () async throws -> Data) {
        let shortest = TimeInterval(VoiceRecording.minimumLearningSamples) / TimeInterval(SpeakerEmbedder.sampleRate)
        let voices = transcripts.map { TranscriptVoices($0, linesAreSpeakerTurns: linesAreSpeakerTurns) }
        self.id = id
        self.startedAt = startedAt
        self.pcm16 = pcm16
        isEligible = (shortest...Self.longest).contains(finishedAt.timeIntervalSince(startedAt))
            && voices.contains(where: \.teaches) && !voices.contains(where: \.marksAnotherSpeaker)
    }
}

nonisolated public struct VoiceHistory: Sendable {
    private static let recordingLimit = 100

    private(set) var samples: [VoiceSample] = []
    public private(set) var checked = 0
    public private(set) var unavailable = 0
    public var learned: Int { samples.count }
    var isComplete: Bool { unavailable == 0 || learned + unavailable < VoiceProfile.minimumSupport }

    @concurrent static func search(_ recordings: [VoiceHistoryRecording], isCurrent: @Sendable (Date) -> Bool) async throws -> VoiceHistory {
        var history = VoiceHistory()
        let embedder = try SpeakerEmbedder(modelURL: try SpeakerEmbedder.requireModelURL())
        for recording in recordings.sorted(by: { $0.startedAt > $1.startedAt }).prefix(recordingLimit)
        where history.samples.count < VoiceProfile.capacity && isCurrent(recording.startedAt) {
            try Task.checkCancellation()
            history.checked += 1
            let pcm: Data
            do {
                pcm = try await recording.pcm16()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                history.unavailable += 1
                continue
            }
            var listener = VoiceListener(embedder: embedder, ownVoice: nil)
            try await listener.append(pcm)
            if let embedding = try await listener.finish().learningSample {
                history.samples.insert(VoiceSample(recording: recording.id, startedAt: recording.startedAt, embedding: embedding), at: 0)
            }
        }
        return history
    }
}
