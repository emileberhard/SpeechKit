import Foundation

nonisolated public struct VoiceHistoryRecording: Sendable {
    private static let longest: TimeInterval = 120

    let startedAt: Date
    private let finishedAt: Date
    let pcm16: @Sendable () async throws -> Data

    public init(startedAt: Date, finishedAt: Date, pcm16: @escaping @Sendable () async throws -> Data) {
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.pcm16 = pcm16
    }

    var isEligible: Bool {
        let shortest = TimeInterval(VoiceRecording.minimumLearningSamples) / TimeInterval(SpeakerEmbedder.sampleRate)
        return (shortest...Self.longest).contains(finishedAt.timeIntervalSince(startedAt))
    }
}

nonisolated public struct VoiceHistory: Sendable {
    struct Sample: Sendable {
        let embedding: SpeakerEmbedding
        let startedAt: Date
    }

    private static let recordingLimit = 100
    private static let unavailableLimit = 3

    private(set) var samples: [Sample] = []
    private(set) var isComplete = true
    public private(set) var checked = 0
    public private(set) var unavailable = 0
    public var learned: Int { samples.count }

    @concurrent static func search(_ recordings: [VoiceHistoryRecording], isCurrent: @Sendable (Date) -> Bool) async throws -> VoiceHistory {
        var history = VoiceHistory()
        var unavailableInARow = 0
        let embedder = try SpeakerEmbedder(modelURL: try SpeakerEmbedder.requireModelURL())
        for recording in recordings.sorted(by: { $0.startedAt > $1.startedAt }).prefix(recordingLimit)
        where history.samples.count < VoiceProfile.capacity && isCurrent(recording.startedAt) {
            try Task.checkCancellation()
            history.checked += 1
            let pcm: Data
            do {
                pcm = try await recording.pcm16()
                unavailableInARow = 0
            } catch {
                try Task.checkCancellation()
                history.unavailable += 1
                unavailableInARow += 1
                guard unavailableInARow < unavailableLimit else {
                    history.isComplete = false
                    break
                }
                continue
            }
            var listener = VoiceListener(embedder: embedder, ownVoice: nil)
            try await listener.append(pcm)
            if let embedding = try await listener.finish().learningSample {
                history.samples.insert(Sample(embedding: embedding, startedAt: recording.startedAt), at: 0)
            }
        }
        return history
    }
}
