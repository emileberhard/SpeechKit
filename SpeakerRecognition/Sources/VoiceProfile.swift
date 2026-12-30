import Foundation
import os
import VoicePrints

nonisolated public struct VoiceProfile: Codable, Equatable, Sendable {
    static let capacity = 24
    static let minimumSupport = 5
    private static let agreementThreshold: Float = 0.5
    private static let conflictThreshold: Float = 0.35

    let modelVersion: String
    let createdAt: Date
    private(set) var samples: [VoicePrint<SpeakerModel>] = []
    private(set) var historySince: Date?
    private(set) var searchedRecordings: Int?

    init(modelVersion: String, createdAt: Date) {
        self.modelVersion = modelVersion
        self.createdAt = createdAt
    }

    public var isTrusted: Bool { trustedMean != nil }

    public var reference: OwnVoiceReference? {
        trustedMean.map { OwnVoiceReference(modelVersion: modelVersion, embedding: $0) }
    }

    var learnedSince: Date { historySince ?? createdAt }

    var trustedMean: VoicePrint<SpeakerModel>? { trustedMean(among: samples.count) }

    private func trustedMean(among recordings: Int) -> VoicePrint<SpeakerModel>? {
        let required = max(Self.minimumSupport, recordings / 2 + 1)
        guard samples.count >= required else { return nil }
        let majority = samples.map { sample in
            (sample: sample, support: samples.count { sample.similarity(to: $0) >= Self.agreementThreshold })
        }.filter { $0.support >= required }
        let consistent = majority.filter { candidate in
            majority.allSatisfy { other in
                candidate.support > other.support || candidate.sample.similarity(to: other.sample) >= Self.conflictThreshold
            }
        }
        guard consistent.count >= required else { return nil }
        return VoicePrint<SpeakerModel>.mean(of: consistent.map(\.sample))
    }

    mutating func learn(_ sample: VoicePrint<SpeakerModel>) {
        samples = Array((samples + [sample]).suffix(Self.capacity))
    }

    mutating func adopt(_ history: [VoiceHistory.Sample], unavailable: Int) {
        var rebuilt = self
        rebuilt.samples = history.map(\.embedding)
        rebuilt.historySince = history.map(\.startedAt).min()
        if rebuilt.trustedMean(among: history.count + unavailable) != nil { self = rebuilt }
    }

    mutating func searched(_ recordings: Int) {
        searchedRecordings = recordings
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

    public init(accountDirectory: URL) {
        url = accountDirectory.appendingPathComponent("VoiceProfile.json", isDirectory: false)
    }

    public func profile() throws -> VoiceProfile {
        try loaded()
    }

    public func voice(startedAt: Date) throws -> OwnVoice {
        OwnVoice(embedding: try loaded().trustedMean, store: self, startedAt: startedAt)
    }

    func learn(_ sample: VoicePrint<SpeakerModel>, startedAt: Date) throws {
        try Task.checkCancellation()
        guard isCurrent(startedAt: startedAt) else { return }
        var profile = try loaded()
        profile.learn(sample)
        try write(profile)
        cached = profile
    }

    public func learn(from recordings: [VoiceHistoryRecording]) async throws -> VoiceHistory? {
        let profile = try loaded()
        guard !profile.isTrusted else { return nil }
        let eligible = recordings.filter { $0.isEligible && isCurrent(startedAt: $0.startedAt) }
        guard eligible.count >= (profile.searchedRecordings ?? 0) + VoiceProfile.minimumSupport else { return nil }
        let history = try await VoiceHistory.search(eligible) { self.isCurrent(startedAt: $0) }
        let unchanged = try loaded()
        guard !unchanged.isTrusted, unchanged.createdAt == profile.createdAt else { return nil }
        var current = unchanged
        current.adopt(history.samples.filter { isCurrent(startedAt: $0.startedAt) }, unavailable: history.unavailable)
        if history.isComplete { current.searched(eligible.count { isCurrent(startedAt: $0.startedAt) }) }
        if current != unchanged {
            try write(current)
            cached = current
        }
        return history
    }

    public nonisolated func retire() {
        lifetime.withLock { $0.isActive = false }
    }

    nonisolated func isCurrent(startedAt: Date) -> Bool {
        lifetime.withLock { $0.isActive && startedAt >= ($0.forgottenAt ?? .distantPast) }
    }

    public func forget(learnedBefore date: Date) throws {
        lifetime.withLock { $0.forgottenAt = max($0.forgottenAt ?? date, date) }
        guard try loaded().learnedSince < date else { return }
        try discard(createdAt: date)
    }

    private func loaded() throws -> VoiceProfile {
        if let cached { return cached }
        guard FileManager.default.fileExists(atPath: url.path) else { return remember(VoiceProfile(modelVersion: SpeakerModel.version, createdAt: .now)) }
        let data = try Data(contentsOf: url)
        struct Origin: Decodable { let modelVersion: String }
        do {
            guard try JSONDecoder().decode(Origin.self, from: data).modelVersion == SpeakerModel.version else {
                try discard(createdAt: .now)
                return try loaded()
            }
            return remember(try JSONDecoder().decode(VoiceProfile.self, from: data))
        } catch is DecodingError {
            try discard(createdAt: .now)
            throw VoiceFilterError.profileUnreadable
        }
    }

    private func discard(createdAt date: Date) throws {
        cached = VoiceProfile(modelVersion: SpeakerModel.version, createdAt: date)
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
