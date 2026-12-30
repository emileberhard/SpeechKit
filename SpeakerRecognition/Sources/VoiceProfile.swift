import Foundation
import os
import VoicePrints

nonisolated struct VoiceSample: Codable, Equatable, Sendable {
    let recording: UUID
    let startedAt: Date
    let embedding: VoicePrint<SpeakerModel>
}

nonisolated struct SharedSample: Codable, Sendable {
    let recording: UUID
    let startedAt: Date
    let values: [Float]

    init(_ sample: VoiceSample) {
        recording = sample.recording
        startedAt = sample.startedAt
        values = sample.embedding.values
    }

    var sample: VoiceSample? {
        VoicePrint(normalizing: values).map { VoiceSample(recording: recording, startedAt: startedAt, embedding: $0) }
    }
}

nonisolated public struct VoiceProfile: Codable, Equatable, Sendable {
    static let format = 2
    static let capacity = 24
    static let minimumSupport = 5
    private static let agreementThreshold: Float = 0.5
    private static let conflictThreshold: Float = 0.35

    private(set) var format = Self.format
    private(set) var modelVersion = SpeakerModel.version
    private(set) var forgottenAt: Date?
    private(set) var samples: [VoiceSample] = []
    private(set) var searchedRecordings: Int?

    init(forgottenAt: Date? = nil) {
        self.forgottenAt = forgottenAt
    }

    public var isTrusted: Bool { trustedMean != nil }

    public var reference: OwnVoiceReference? {
        trustedMean.map { OwnVoiceReference(embedding: $0) }
    }

    var trustedMean: VoicePrint<SpeakerModel>? { Self.trustedMean(of: samples, among: samples.count) }

    private static func trustedMean(of samples: [VoiceSample], among recordings: Int) -> VoicePrint<SpeakerModel>? {
        supporters(among: samples, of: recordings).flatMap { VoicePrint<SpeakerModel>.mean(of: $0.map(\.embedding)) }
    }

    private static func supporters(among samples: [VoiceSample], of recordings: Int) -> [VoiceSample]? {
        let required = max(minimumSupport, recordings / 2 + 1)
        guard samples.count >= required else { return nil }
        let majority = samples.map { sample in
            (sample: sample, support: samples.count { sample.embedding.similarity(to: $0.embedding) >= agreementThreshold })
        }.filter { $0.support >= required }
        let consistent = majority.filter { candidate in
            majority.allSatisfy { other in
                candidate.support > other.support || candidate.sample.embedding.similarity(to: other.sample.embedding) >= conflictThreshold
            }
        }
        return consistent.count >= required ? consistent.map(\.sample) : nil
    }

    private static func selfSupporting(_ samples: [VoiceSample]) -> [VoiceSample]? {
        var kept = samples
        while let supporters = supporters(among: kept, of: kept.count) {
            if supporters.count == kept.count { return kept }
            kept = supporters
        }
        return nil
    }

    private static func newest(_ samples: [VoiceSample]) -> [VoiceSample] {
        var recordings: Set<UUID> = []
        return Array(samples.filter { recordings.insert($0.recording).inserted }
            .sorted { ($0.startedAt, $0.recording.uuidString) < ($1.startedAt, $1.recording.uuidString) }
            .suffix(capacity))
    }

    private static func matching(_ voice: VoicePrint<SpeakerModel>, in samples: [VoiceSample]) -> [VoiceSample] {
        samples.filter { $0.embedding.similarity(to: voice) >= agreementThreshold }
    }

    mutating func learn(_ sample: VoiceSample) {
        if let voice = trustedMean, Self.matching(voice, in: [sample]).isEmpty { return }
        samples = Self.newest(samples + [sample])
    }

    mutating func adopt(_ history: [VoiceSample], unavailable: Int) {
        let combined = Self.newest(samples + history)
        if Self.trustedMean(of: combined, among: combined.count + unavailable) != nil { samples = combined }
    }

    mutating func searched(_ recordings: Int) {
        searchedRecordings = recordings
    }

    mutating func forget(before date: Date) {
        guard date > forgottenAt ?? .distantPast else { return }
        forgottenAt = date
        samples.removeAll { $0.startedAt < date }
        searchedRecordings = nil
    }

    mutating func merge(_ shared: SharedVoice, sharingSamples: Bool) -> SharedVoice {
        var shared = shared
        if let date = shared.forgottenAt { forget(before: date) }
        if let date = forgottenAt { shared.forget(before: date) }
        guard sharingSamples else { return shared }
        let published = Self.newest((shared.samples[modelVersion] ?? []).compactMap(\.sample))
        let established = Self.trustedMean(of: published, among: published.count)
        guard let voice = established ?? trustedMean else { return shared }
        if let combined = Self.selfSupporting(Self.newest(Self.matching(voice, in: published + samples))) {
            samples = combined
            shared.samples[modelVersion] = combined.map(SharedSample.init)
        } else if established != nil {
            samples = published
        }
        return shared
    }
}

nonisolated package struct SharedVoice: Codable, Sendable {
    private(set) var forgottenAt: Date?
    fileprivate(set) var samples: [String: [SharedSample]] = [:]

    package init() {}

    mutating func forget(before date: Date) {
        forgottenAt = max(forgottenAt ?? date, date)
        samples = samples.mapValues { $0.filter { $0.startedAt >= date } }.filter { !$0.value.isEmpty }
    }

    package func isWorthSaving(over saved: SharedVoice) -> Bool {
        if forgottenAt != saved.forgottenAt { return true }
        return samples.contains { model, samples in
            guard let newest = samples.map(\.startedAt).max(), let published = saved.samples[model]?.map(\.startedAt).max() else { return true }
            return newest > published && (samples.count < VoiceProfile.capacity || newest.timeIntervalSince(published) >= 86_400)
        }
    }
}

public actor VoiceProfileStore {
    private struct Lifetime: Sendable {
        var isActive = true
        var forgottenAt: Date?
    }

    private struct Origin: Decodable {
        let modelVersion: String
        let format: Int?
        let forgottenAt: Date?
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

    public func voice(recording: UUID, startedAt: Date) throws -> OwnVoice {
        OwnVoice(embedding: try loaded().trustedMean, store: self, recording: recording, startedAt: startedAt)
    }

    func learn(_ sample: VoiceSample) throws {
        try Task.checkCancellation()
        guard isCurrent(startedAt: sample.startedAt) else { return }
        try update { $0.learn(sample) }
    }

    public func learn(from recordings: [VoiceHistoryRecording]) async throws -> VoiceHistory? {
        let profile = try loaded()
        guard !profile.isTrusted else { return nil }
        let eligible = recordings.filter { $0.isEligible && isCurrent(startedAt: $0.startedAt) }
        guard eligible.count >= (profile.searchedRecordings ?? 0) + VoiceProfile.minimumSupport else { return nil }
        let history = try await VoiceHistory.search(eligible) { self.isCurrent(startedAt: $0) }
        guard try !loaded().isTrusted else { return nil }
        try update { current in
            current.adopt(history.samples.filter { isCurrent(startedAt: $0.startedAt) }, unavailable: history.unavailable)
            if history.isComplete { current.searched(eligible.count { isCurrent(startedAt: $0.startedAt) }) }
        }
        return history
    }

    package func merge(_ shared: SharedVoice, sharingSamples: Bool) throws -> SharedVoice {
        try requireActive()
        return try update { $0.merge(shared, sharingSamples: sharingSamples) }
    }

    package nonisolated func requireActive() throws {
        try Task.checkCancellation()
        guard lifetime.withLock({ $0.isActive }) else { throw CancellationError() }
    }

    public nonisolated func retire() {
        lifetime.withLock { $0.isActive = false }
    }

    nonisolated func isCurrent(startedAt: Date) -> Bool {
        lifetime.withLock { $0.isActive && startedAt >= ($0.forgottenAt ?? .distantPast) }
    }

    public func forget(learnedBefore date: Date) throws {
        lifetime.withLock { $0.forgottenAt = max($0.forgottenAt ?? date, date) }
        try update { $0.forget(before: date) }
    }

    private func update<Result>(_ change: (inout VoiceProfile) throws -> Result) throws -> Result {
        let saved = try loaded()
        var profile = saved
        let result = try change(&profile)
        if profile != saved {
            try write(profile)
            remember(profile)
        }
        return result
    }

    private func loaded() throws -> VoiceProfile {
        if let cached { return cached }
        guard FileManager.default.fileExists(atPath: url.path) else { return remember(VoiceProfile()) }
        let data = try Data(contentsOf: url)
        let origin = try? JSONDecoder().decode(Origin.self, from: data)
        if let origin, origin.modelVersion != SpeakerModel.version || origin.format != VoiceProfile.format {
            return remember(VoiceProfile(forgottenAt: origin.forgottenAt))
        }
        do { return remember(try JSONDecoder().decode(VoiceProfile.self, from: data)) } catch is DecodingError {
            let known = lifetime.withLock { $0.forgottenAt }
            let fresh = VoiceProfile(forgottenAt: [origin?.forgottenAt, known].compactMap(\.self).max())
            try write(fresh)
            remember(fresh)
            throw VoiceFilterError.profileUnreadable
        }
    }

    @discardableResult private func remember(_ profile: VoiceProfile) -> VoiceProfile {
        cached = profile
        if let date = profile.forgottenAt { lifetime.withLock { $0.forgottenAt = max($0.forgottenAt ?? date, date) } }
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
