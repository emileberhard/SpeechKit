import Foundation
import os

nonisolated public struct VoiceProfile: Codable, Equatable, Sendable {
    static let capacity = 24
    private static let minimumSupport = 5
    private static let learningThreshold: Float = 0.5

    let modelVersion: String
    let createdAt: Date
    private(set) var samples: [SpeakerEmbedding] = []
    private(set) var historySince: Date?

    init(modelVersion: String, createdAt: Date) {
        self.modelVersion = modelVersion
        self.createdAt = createdAt
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        modelVersion = try values.decode(String.self, forKey: .modelVersion)
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        historySince = try values.decodeIfPresent(Date.self, forKey: .historySince)
        if values.contains(.samples) {
            samples = try values.decode([SpeakerEmbedding].self, forKey: .samples)
        } else {
            enum Legacy: CodingKey { case candidates, exemplars, recentMatches }
            let old = try decoder.container(keyedBy: Legacy.self)
            let matches = try old.decode([Bool].self, forKey: .recentMatches)
            let exemplars = try old.decode([SpeakerEmbedding].self, forKey: .exemplars)
            let candidates = try old.decode([SpeakerEmbedding].self, forKey: .candidates)
            if matches.count == 10 && matches.count(where: { $0 }) <= matches.count / 2 {
                historySince = createdAt
            } else {
                samples = exemplars + candidates
            }
        }
    }

    public var learnedSince: Date { historySince ?? createdAt }
    public var isTrusted: Bool { trustedMean != nil }

    var trustedMean: SpeakerEmbedding? {
        let required = max(Self.minimumSupport, samples.count / 2 + 1)
        guard samples.count >= required else { return nil }
        let majority = samples.map { sample in
            (sample: sample, support: samples.count { sample.similarity(to: $0) >= Self.learningThreshold })
        }.filter { $0.support >= required }
        let consistent = majority.filter { candidate in
            majority.allSatisfy { other in
                candidate.support > other.support || candidate.sample.similarity(to: other.sample) >= VoiceFilter.sameVoiceThreshold
            }
        }
        guard consistent.count >= required else { return nil }
        return SpeakerEmbedding.mean(of: consistent.map(\.sample))
    }

    mutating func learn(_ sample: SpeakerEmbedding) {
        samples = Array((samples + [sample]).suffix(Self.capacity))
    }

    mutating func learnHistory(_ history: [VoiceHistoryCandidate]) {
        samples = Array((history.map(\.embedding) + samples).suffix(Self.capacity))
        historySince = history.map(\.startedAt).min() ?? createdAt
    }
}

public actor VoiceProfileStore {
    private struct Lifetime: Sendable {
        var isActive = true
        var forgottenAt: Date?
    }

    private nonisolated let lifetime = OSAllocatedUnfairLock(initialState: Lifetime())
    private let url: URL
    private var cached: VoiceProfile?
    private var forgottenAt: Date?

    public init(accountDirectory: URL) {
        url = accountDirectory.appendingPathComponent("VoiceProfile.json", isDirectory: false)
    }

    public func profile() throws -> VoiceProfile {
        try loaded()
    }

    func learn(_ candidate: SpeakerEmbedding, startedAt: Date) throws {
        try Task.checkCancellation()
        guard isCurrent(startedAt: startedAt) else { return }
        var profile = try loaded()
        profile.learn(candidate)
        try write(profile)
        cached = profile
    }

    public func beginHistory() throws -> VoiceHistoryWindow? {
        var profile = try loaded()
        guard profile.historySince == nil else { return nil }
        guard !profile.isTrusted else {
            profile.learnHistory([])
            try write(profile)
            cached = profile
            return nil
        }
        return VoiceHistoryWindow(start: forgottenAt ?? .distantPast, end: profile.createdAt)
    }

    public func learnHistory(_ candidates: [VoiceHistoryCandidate], in window: VoiceHistoryWindow) throws -> VoiceProfile? {
        var profile = try loaded()
        guard profile.createdAt == window.end, profile.historySince == nil else { return nil }
        let eligible = candidates.filter { $0.startedAt >= forgottenAt ?? .distantPast }
        profile.learnHistory(profile.isTrusted ? [] : eligible)
        try write(profile)
        cached = profile
        return profile
    }

    public nonisolated func retire() {
        lifetime.withLock { $0.isActive = false }
    }

    nonisolated func isCurrent(startedAt: Date) -> Bool {
        lifetime.withLock { $0.isActive && startedAt >= ($0.forgottenAt ?? .distantPast) }
    }

    public func forget(learnedBefore date: Date) throws {
        lifetime.withLock { $0.forgottenAt = max($0.forgottenAt ?? date, date) }
        forgottenAt = max(forgottenAt ?? date, date)
        guard try loaded().learnedSince < date else { return }
        try discard(createdAt: date)
    }

    private func loaded() throws -> VoiceProfile {
        if let cached { return cached }
        guard FileManager.default.fileExists(atPath: url.path) else { return remember(VoiceProfile(modelVersion: SpeakerEmbedder.modelVersion, createdAt: .now)) }
        let data = try Data(contentsOf: url)
        guard let stored = try? JSONDecoder().decode(VoiceProfile.self, from: data) else {
            try discard(createdAt: .now)
            throw VoiceFilterError.profileUnreadable
        }
        guard stored.modelVersion == SpeakerEmbedder.modelVersion else {
            try discard(createdAt: .now)
            return try loaded()
        }
        return remember(stored)
    }

    private func discard(createdAt date: Date) throws {
        cached = VoiceProfile(modelVersion: SpeakerEmbedder.modelVersion, createdAt: date)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    private func remember(_ profile: VoiceProfile) -> VoiceProfile {
        cached = profile
        return profile
    }

    private func write(_ profile: VoiceProfile) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        let writeOptions = options
        try lifetime.withLock { state in
            try Task.checkCancellation()
            guard state.isActive else { throw CancellationError() }
            try JSONEncoder().encode(profile).write(to: url, options: writeOptions)
        }
        var excluded = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try excluded.setResourceValues(values)
    }
}
