import AVFoundation
import Foundation
import SpeechKit
import Testing
import VoicePrints
@testable import SpeakerRecognition

enum SpeakerFixtures {
    struct Reference: Decodable {
        let modelVersion: String
        let embeddings: [String: [Float]]
    }

    static func reference() throws -> Reference {
        try JSONDecoder().decode(Reference.self, from: Data(contentsOf: Bundle.module.url(forResource: "SpeakerModelReference", withExtension: "json")!))
    }

    static func modelURL() throws -> URL {
        try #require(SpeakerEmbedder.bundledModelURL)
    }

    static func embedder() throws -> SpeakerEmbedder {
        try SpeakerEmbedder(modelURL: modelURL())
    }

    static func speech(_ name: String) throws -> [Float] {
        let file = try AVAudioFile(forReading: Bundle.module.url(forResource: name, withExtension: "wav")!)
        let input = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: input)
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let converter = try #require(AVAudioConverter(from: file.processingFormat, to: format))
        let capacity = AVAudioFrameCount(Double(input.frameLength) * 16_000 / file.processingFormat.sampleRate) + 1_024
        let output = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity))
        nonisolated(unsafe) let source = input
        nonisolated(unsafe) var supplied = false
        var failure: NSError?
        converter.convert(to: output, error: &failure) { _, status in
            defer { supplied = true }
            status.pointee = supplied ? .endOfStream : .haveData
            return supplied ? nil : source
        }
        if let failure { throw failure }
        return Array(UnsafeBufferPointer(start: output.floatChannelData![0], count: Int(output.frameLength)))
    }

    static func continuousSpeech(_ name: String) throws -> [Float] {
        let samples = try speech(name)
        return stride(from: 0, through: samples.count - 160, by: 160).flatMap { start -> [Float] in
            let frame = samples[start..<start + 160]
            let rms = sqrt(frame.reduce(Float.zero) { $0 + $1 * $1 } / 160)
            return rms > 0.02 ? frame.map { $0 * 0.1 / rms } : []
        }
    }

    static func ownVoiceAfterAnother(ownSeconds: Double) throws -> (own: [Float], samples: [Float]) {
        let own = try continuousSpeech("sv-teen-note")
        let other = try continuousSpeech("en-teen-note").dropFirst(48_000).prefix(64_000)
        return (own, Array(other) + own.prefix(Int(ownSeconds * 16_000)))
    }

    static func pcm16(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            var value = Int16(max(-1, min(1, sample)) * 32_767).littleEndian
            withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
        }
        return data
    }

    static let silence = [Float](repeating: 0, count: 16_000)
}

nonisolated private func axis(_ index: Int, _ weight: Float = 1, plus other: Int? = nil, _ otherWeight: Float = 0) -> VoicePrint<SpeakerModel> {
    var values = [Float](repeating: 0, count: 192)
    values[index] = weight
    if let other { values[other] += otherWeight }
    return VoicePrint<SpeakerModel>(normalizing: values)!
}

@Suite("Speaker model")
struct SpeakerModelTests {
    @Test func theBundledModelEmbedsSpeechLikeTheReference() async throws {
        let reference = try SpeakerFixtures.reference()
        #expect(reference.modelVersion == SpeakerModel.version)
        let embedder = try SpeakerFixtures.embedder()
        for (name, expected) in reference.embeddings {
            let produced = try await embedder.embedding(ofWindow: Array(try SpeakerFixtures.speech(name).prefix(SpeakerEmbedder.windowSamples)))
            #expect(try produced.similarity(to: #require(VoicePrint<SpeakerModel>(normalizing: expected))) >= 0.99, "\(name)")
        }
    }
}

@Suite("Voice watch")
struct VoiceWatchTests {
    @Test func piecesEndAtPausesAndAfterTenSeconds() {
        var signal = [Float](repeating: 0.001, count: 16_000)
        for _ in 0..<3 {
            signal += (0..<32_000).map { 0.3 * sin(Float($0) * 0.2) }
            signal += [Float](repeating: 0.001, count: 16_000)
        }
        signal += (0..<400_000).map { 0.3 * sin(Float($0) * 0.2) }
        var segmenter = VoicedPieceSegmenter()
        var pieces: [Range<Int>] = []
        for start in stride(from: 0, to: signal.count, by: 1_600) {
            pieces += segmenter.append(Array(signal[start..<min(start + 1_600, signal.count)]))
        }
        pieces += segmenter.finish().map { [$0] } ?? []

        #expect(pieces.count == 6)
        for piece in pieces.prefix(3) { #expect(abs(piece.count - 32_000) <= 800) }
        #expect(pieces.dropFirst(3).map(\.count).prefix(2).allSatisfy { $0 <= 160_000 && $0 > 158_000 })
    }

    @Test(arguments: [3.1, 4.1, 5.0])
    func aContinuousMixRequestsLabelsAgainstTheTrustedProfile(ownSeconds: Double) async throws {
        let embedder = try SpeakerFixtures.embedder()
        let mix = try SpeakerFixtures.ownVoiceAfterAnother(ownSeconds: ownSeconds)
        let ownVoice = try await embedder.embedding(of: mix.own)
        var listener = VoiceListener(embedder: embedder, ownVoice: ownVoice)
        let pcm = SpeakerFixtures.pcm16(mix.samples)
        for start in stride(from: 0, to: pcm.count, by: 3_200) {
            try await listener.append(pcm.subdata(in: start..<min(start + 3_200, pcm.count)))
        }
        let recording = try await listener.finish()
        #expect(recording.pieces.count == 1)
        #expect(recording.requestsLabels)
        #expect(recording.containsMixedVoices)
        #expect(recording.learningSample == nil)
    }

    @Test(arguments: [1, 2])
    func isolatedUncertainWindowsStillAllowCoherentLearning(count: Int) async throws {
        let embedder = try SpeakerFixtures.embedder()
        let pcm = SpeakerFixtures.pcm16(try SpeakerFixtures.speech("en-developer-message"))
        let windows = (0..<6).map { index in
            VoicedPiece(samples: index * 16_000..<index * 16_000 + 32_000, embedding: index < count ? axis(index + 1) : axis(0))
        }
        let recording = VoiceRecording(audio: SpeakerAudio(embedder: embedder, pcm: PCM16Audio(pcm)),
                                       pieces: [VoicedPiece(samples: 0..<128_000, embedding: axis(0))], isComplete: true,
                                       windows: windows, ownVoice: axis(0))
        #expect(!recording.containsMixedVoices)
        #expect(recording.learningSample != nil)
    }

    @Test func aTrustedVoiceDoesNotLearnFromAnotherSpeaker() async throws {
        var profile = VoiceProfile()
        for _ in 0..<24 { profile.learn(axis(0)) }
        #expect(profile.isTrusted)
        let embedder = try SpeakerFixtures.embedder()
        let other = try SpeakerFixtures.speech("en-developer-message")
        var listener = VoiceListener(embedder: embedder, ownVoice: profile.trustedMean)
        try await listener.append(SpeakerFixtures.pcm16(other))
        let recording = try await listener.finish()
        #expect(!recording.requestsLabels)
        #expect(!recording.containsMixedVoices)
        let candidate = try #require(recording.learningSample)
        #expect(candidate.similarity(to: try #require(profile.trustedMean)) < 0.35)
        for _ in 0..<24 { profile.learn(candidate) }
        #expect(try #require(profile.trustedMean).similarity(to: axis(0)) > 0.99)
    }

    @Test func anotherVoiceIsHeardOnlyWhenOneSpeaks() async throws {
        let modelURL = try SpeakerFixtures.modelURL()
        func watch(_ names: [String]) async throws -> VoiceRecording {
            let watch = VoiceWatch(modelURL: modelURL, ownVoice: nil)
            var samples: [Float] = []
            for name in names { samples += try SpeakerFixtures.speech(name) + SpeakerFixtures.silence }
            let pcm = SpeakerFixtures.pcm16(samples)
            for offset in stride(from: 0, to: pcm.count, by: 3_200) { watch.append(pcm.subdata(in: offset..<min(offset + 3_200, pcm.count))) }
            watch.finish()
            return try await watch.recording
        }

        let one = try await watch(["en-developer-message", "en-short-long-rushed"])
        #expect(one.isComplete && one.pieces.count >= 2)
        #expect(!one.otherVoiceHeard)
        #expect(one.learningSample != nil)

        let two = try await watch(["en-teen-note", "en-landlord-email"])
        #expect(two.containsMixedVoices)
        #expect(two.learningSample == nil)

        let interrupted = try await watch(["en-short-long-rushed", "en-teen-note"])
        #expect(interrupted.otherVoiceHeard)
    }
}

@Suite("Voice filter")
struct VoiceFilterTests {
    private func phrase(_ speaker: Int, _ text: String, seconds: Double, at start: Int = 0) -> SpeakerPhrase {
        let words = stride(from: 0, to: Int(seconds * 1_000), by: 500).map {
            Duration.milliseconds(start + $0) ..< Duration.milliseconds(start + $0 + 400)
        }
        return SpeakerPhrase(speaker: speaker, text: text, words: words)
    }

    @Test func labelsMergeCloseWordsAndKeepTheLongestEvidenceFirst() {
        let labels = VoiceFilter.labels(in: [
            SpeakerPhrase(speaker: 0, text: "a", words: [.milliseconds(0) ..< .milliseconds(400), .milliseconds(500) ..< .milliseconds(800)]),
            SpeakerPhrase(speaker: 1, text: "b", words: [.milliseconds(900) ..< .milliseconds(1100)]),
            SpeakerPhrase(speaker: 0, text: "c", words: [.milliseconds(2000) ..< .milliseconds(3500)]),
        ])
        #expect(labels == [
            SpeakerLabel(speaker: 0, speechMilliseconds: 2_300, evidence: [1_950..<3_550, 0..<850]),
            SpeakerLabel(speaker: 1, speechMilliseconds: 200, evidence: [850..<1_150]),
        ])
        #expect(labels[0].isJudged && !labels[1].isJudged)
        #expect(labels[0].evidenceSamples(sampleRate: 16_000).first == 31_200..<56_800)
    }

    @Test func wordTimesKeepExactMillisecondsAtLongOffsets() {
        let phrase = SpeakerPhrase(speaker: 0, text: "Mine.", words: [.milliseconds(293_149) ..< .milliseconds(295_149)])
        let labels = VoiceFilter.labels(in: [phrase])
        #expect(labels == [SpeakerLabel(speaker: 0, speechMilliseconds: 2_000, evidence: [293_099..<295_199])])
        let invalid = SpeakerPhrase(speaker: 1, text: "Uncertain.", words: [
            .milliseconds(-1) ..< .zero,
            .seconds(Int64.max - 1) ..< .seconds(Int64.max),
        ])
        #expect(VoiceFilter.labels(in: [invalid]) == [SpeakerLabel(speaker: 1, speechMilliseconds: 0, evidence: [])])
    }

    @Test func evidenceStopsAtSixSeconds() {
        let label = VoiceFilter.labels(in: [SpeakerPhrase(speaker: 0, text: "a", words: [.milliseconds(0) ..< .milliseconds(6000), .milliseconds(7000) ..< .milliseconds(13000)])])[0]
        #expect(label.evidence.reduce(0) { $0 + $1.count } == 6_000)
    }

    @Test func shortTurnsNeedAStrongAnchorAndTwoClearRejections() {
        let labels = [
            SpeakerLabel(speaker: 0, speechMilliseconds: 1_200, evidence: []),
            SpeakerLabel(speaker: 1, speechMilliseconds: 1_500, evidence: []),
            SpeakerLabel(speaker: 2, speechMilliseconds: 1_100, evidence: []),
            SpeakerLabel(speaker: 3, speechMilliseconds: 999, evidence: []),
            SpeakerLabel(speaker: 4, speechMilliseconds: 1_400, evidence: []),
        ]
        let embeddings = [
            0: axis(0, 0.8, plus: 9, 0.6),
            1: axis(1, 1, plus: 0, 0.1),
            2: axis(2, 1, plus: 0, 0.35),
            3: axis(3),
            4: axis(0, 0.4, plus: 4, 0.9165),
        ]
        #expect(VoiceFilter.keptSpeakers(of: labels, embeddings: embeddings, ownVoice: axis(0), dropsUnjudged: false) == [0, 2, 3, 4])
        #expect(VoiceFilter.keptSpeakers(of: labels, embeddings: embeddings, ownVoice: axis(0), dropsUnjudged: true) == [0, 2, 4])
        for dropsUnjudged in [false, true] {
            #expect(VoiceFilter.keptSpeakers(of: Array(labels.dropFirst()), embeddings: embeddings, ownVoice: axis(0),
                                             dropsUnjudged: dropsUnjudged) == nil)
        }
    }

    @Test func anotherPersonIsDroppedAndShortLabelsAreKept() {
        let phrases = [phrase(0, "Mine.", seconds: 5), phrase(1, "Theirs.", seconds: 3, at: 6_000), phrase(2, "Hm?", seconds: 1, at: 10_000)]
        let labels = VoiceFilter.labels(in: phrases)
        let kept = VoiceFilter.keptSpeakers(of: labels, embeddings: [0: axis(0), 1: axis(1)], ownVoice: axis(0), dropsUnjudged: false)
        #expect(kept == [0, 2])
        #expect(VoiceFilter.text(of: phrases, keeping: kept ?? []) == "Mine. Hm?")
    }

    @Test(arguments: [
        ("", true, false, false),
        (" \n\t", true, false, false),
        ("[music]", true, false, false),
        ("…", true, false, false),
        ("One.", true, false, true),
        ("One.\n", true, false, true),
        ("One.\n[laughter]", true, false, true),
        ("One.\n\n Two.\r\nThree.", true, true, false),
        ("One.\nTwo.", false, false, true),
    ] as [(String, Bool, Bool, Bool)])
    func onlyASecondLineWithWordsMarksAnotherSpeaker(transcript: String, linesAreSpeakerTurns: Bool, marksAnotherSpeaker: Bool, teaches: Bool) {
        let voices = TranscriptVoices(transcript, linesAreSpeakerTurns: linesAreSpeakerTurns)
        #expect(voices.marksAnotherSpeaker == marksAnotherSpeaker && voices.teaches == teaches)
    }

    @Test(arguments: [
        ("a split user", [0: axis(0), 1: axis(0, 0.6, plus: 2, 0.8)]),
        ("the user's other label matches only this recording", [0: axis(0, 0.8, plus: 3, 0.6), 1: axis(3)]),
        ("the user is not recognizably there", [0: axis(1), 1: axis(2)]),
    ] as [(String, [Int: VoicePrint<SpeakerModel>])])
    func everythingIsKeptWhenNoLabelIsRejectedTwice(_ name: String, embeddings: [Int: VoicePrint<SpeakerModel>]) {
        let labels = VoiceFilter.labels(in: [phrase(0, "a", seconds: 4), phrase(1, "b", seconds: 4, at: 5_000)])
        #expect(VoiceFilter.keptSpeakers(of: labels, embeddings: embeddings, ownVoice: axis(0), dropsUnjudged: true) == nil, "\(name)")
    }
}

extension VoiceProfile {
    mutating func learn(_ embedding: VoicePrint<SpeakerModel>) {
        learn(VoiceSample(recording: UUID(), startedAt: (samples.last?.startedAt ?? .now) + 1, embedding: embedding))
    }
}

extension VoiceProfileStore {
    func learn(_ embedding: VoicePrint<SpeakerModel>, startedAt: Date) throws {
        try learn(VoiceSample(recording: UUID(), startedAt: startedAt, embedding: embedding))
    }
}

extension SharedVoice {
    fileprivate var recordings: [VoiceSample]? { samples[SpeakerModel.version]?.compactMap(\.sample) }
}

@Suite("Shared voice")
struct SharedVoiceTests {
    private static let start = Date(timeIntervalSinceReferenceDate: 1_000)

    private func profile(_ voices: [Int], from offset: TimeInterval = 0) -> VoiceProfile {
        var profile = VoiceProfile()
        for (index, voice) in voices.enumerated() {
            profile.learn(VoiceSample(recording: UUID(), startedAt: Self.start + offset + Double(index), embedding: axis(voice)))
        }
        return profile
    }

    @Test func onlyATrustedVoiceIsSharedAndWithoutOtherPeople() throws {
        var learning = profile([0, 0, 0, 0])
        #expect(learning.merge(SharedVoice(), sharingSamples: true).samples.isEmpty)

        var learned = profile([0, 0, 1, 0, 0, 0])
        let shared = learned.merge(SharedVoice(), sharingSamples: true)
        #expect(shared.recordings?.map(\.embedding) == Array(repeating: axis(0), count: 5))
        #expect(shared.isWorthSaving(over: SharedVoice()))

        var unshared = profile([0, 0, 0, 0, 0])
        #expect(unshared.merge(SharedVoice(), sharingSamples: false).samples.isEmpty)
    }

    @Test func aNewDeviceTakesTheSharedVoiceAndACompetingOneCannotReplaceIt() throws {
        var first = profile([0, 0, 0, 0, 0])
        let shared = first.merge(SharedVoice(), sharingSamples: true)

        var empty = profile([])
        #expect(empty.merge(shared, sharingSamples: true).recordings == shared.recordings)
        #expect(empty.trustedMean == axis(0))

        var guest = profile(Array(repeating: 1, count: 24), from: 100)
        #expect(guest.merge(shared, sharingSamples: true).recordings == shared.recordings)
        #expect(guest.trustedMean == axis(0))
    }

    @Test func aForgottenVoiceStaysForgottenOnADeviceThatWasOffline() throws {
        var phone = profile([0, 0, 0, 0, 0])
        var shared = phone.merge(SharedVoice(), sharingSamples: true)
        var laptop = profile([0, 0, 0, 0, 0], from: 2)
        phone.forget(before: Self.start + 50)
        let before = shared
        shared = phone.merge(shared, sharingSamples: true)
        #expect(shared.samples.isEmpty && shared.isWorthSaving(over: before))

        laptop.learn(VoiceSample(recording: UUID(), startedAt: Self.start + 60, embedding: axis(0)))
        #expect(laptop.merge(shared, sharingSamples: true).samples.isEmpty)
        #expect(laptop.samples.count == 1 && !laptop.isTrusted)
    }

    @Test func anotherModelsSamplesAreKeptUntilTheVoiceIsForgotten() throws {
        let sample = #"{"recording":"\#(UUID().uuidString)","startedAt":1000,"values":[0.5,0.5]}"#
        let published = try JSONDecoder().decode(SharedVoice.self, from: Data(#"{"samples":{"newer":[\#(sample)]}}"#.utf8))
        var current = profile([0, 0, 0, 0, 0])
        let both = current.merge(published, sharingSamples: true)
        #expect(both.samples["newer"]?.map(\.values) == [[0.5, 0.5]] && both.samples.count == 2)
        #expect(current.trustedMean == axis(0))
        current.forget(before: Self.start + 50)
        #expect(current.merge(both, sharingSamples: true).samples.isEmpty)
    }

    @Test func aFullVoiceIsRenewedAtMostDaily() throws {
        var profile = profile(Array(repeating: 0, count: 24))
        let saved = profile.merge(SharedVoice(), sharingSamples: true)
        func learnAndMerge(at offset: TimeInterval) -> SharedVoice {
            profile.learn(VoiceSample(recording: UUID(), startedAt: Self.start + offset, embedding: axis(0)))
            return profile.merge(saved, sharingSamples: true)
        }
        #expect(!learnAndMerge(at: 3_600).isWorthSaving(over: saved))
        #expect(learnAndMerge(at: 90_000).isWorthSaving(over: saved))
    }

    private func profile(degrees: [Double]) -> VoiceProfile {
        var profile = VoiceProfile()
        profile.adopt(degrees.enumerated().map { index, degree in
            VoiceSample(recording: UUID(), startedAt: Self.start + Double(index),
                        embedding: axis(0, Float(cos(degree * .pi / 180)), plus: 1, Float(sin(degree * .pi / 180))))
        }, unavailable: 0)
        return profile
    }

    @Test func idleDevicesSettleOnOneVoice() throws {
        var devices = [profile(degrees: [-12, -12, 0, 30, 30, 54, 62]), VoiceProfile()]
        #expect(devices[0].isTrusted)
        var shared = SharedVoice()
        var saves = 0
        for round in 0..<8 {
            let merged = devices[round % 2].merge(shared, sharingSamples: true)
            if merged.isWorthSaving(over: shared) { shared = merged; saves += 1 }
        }
        #expect(saves == 1 && devices.allSatisfy(\.isTrusted))
        #expect(devices[0].samples.map(\.recording) == devices[1].samples.map(\.recording))
    }

    @Test func aVoiceThatCannotStandAloneIsNotShared() throws {
        var author = profile(degrees: [0, 0, 0, 33, -33, 87, -87])
        #expect(author.isTrusted)
        let shared = author.merge(SharedVoice(), sharingSamples: true)
        var reader = VoiceProfile()
        _ = reader.merge(shared, sharingSamples: true)
        #expect(shared.samples.isEmpty || reader.isTrusted)
    }

    @Test func samplesThatSurviveAForgetJoinTheNewVoice() throws {
        var phone = profile([0, 0, 0, 0, 0, 0])
        var shared = phone.merge(SharedVoice(), sharingSamples: true)
        phone.forget(before: Self.start + 3)
        shared = phone.merge(shared, sharingSamples: true)
        #expect(shared.recordings?.count == 3)
        var laptop = profile([0, 0, 0, 0, 0], from: 10)
        #expect(laptop.merge(shared, sharingSamples: true).recordings?.count == 8)
    }
}

@Suite("Voice profile")
struct VoiceProfileTests {
    private func near(_ index: Int, _ seed: Int) -> VoicePrint<SpeakerModel> {
        axis(index, 1, plus: 10 + seed, 0.2)
    }

    @Test func anOutlierNeitherDefinesNorDisablesTheVoice() throws {
        var profile = VoiceProfile()
        for seed in 0..<4 { profile.learn(near(0, seed)) }
        profile.learn(axis(1))
        #expect(!profile.isTrusted)
        profile.learn(near(0, 4))
        profile.learn(axis(2))
        let voice = try #require(profile.trustedMean)
        #expect(voice.similarity(to: axis(0)) > 0.9)
        #expect(voice.similarity(to: axis(1)) == 0)
    }

    @Test func aWeakPairCannotVetoTheRestOfTheVoice() throws {
        var profile = VoiceProfile()
        for _ in 0..<6 { profile.learn(axis(0)) }
        profile.learn(axis(0, 0.7, plus: 1, 0.7))
        profile.learn(axis(0, 0.7, plus: 1, -0.7))
        #expect(try #require(profile.trustedMean).similarity(to: axis(0)) > 0.99)
    }

    @Test(arguments: [(6, 1), (11, 2), (10, 4)])
    func ambiguousSamplesCannotBreakATie(perSpeaker: Int, ambiguous: Int) {
        let voices = (0..<perSpeaker).flatMap { _ in [axis(0), axis(1)] } + (0..<ambiguous).map { _ in axis(0, 1, plus: 1, 1) }
        var profile = VoiceProfile()
        profile.adopt(voices.map { VoiceSample(recording: UUID(), startedAt: .now, embedding: $0) }, unavailable: 0)
        #expect(!profile.isTrusted)
    }

    @Test func aProfileWithoutRecordingsIsLearnedAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"modelVersion":"\#(SpeakerModel.version)","createdAt":0,"samples":[{"values":[1,0]}]}"#.utf8)
            .write(to: directory.appending(path: "VoiceProfile.json"))
        let store = VoiceProfileStore(accountDirectory: directory)
        #expect(try await store.profile().samples.isEmpty)
        try await store.learn(near(0, 0), startedAt: .now)
        #expect(try await VoiceProfileStore(accountDirectory: directory).profile().samples.count == 1)
    }

    @Test func aRecordingCountsOnce() throws {
        var profile = VoiceProfile()
        let sample = VoiceSample(recording: UUID(), startedAt: .now, embedding: axis(0))
        for _ in 0..<5 { profile.learn(sample) }
        profile.adopt([sample], unavailable: 0)
        #expect(profile.samples == [sample] && !profile.isTrusted)
    }

    @Test func theStoreKeepsTheProfileOutOfBackupsAndForgetsItWhenTheModelChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "VoiceProfile.json")

        let store = VoiceProfileStore(accountDirectory: directory)
        for seed in 0..<5 { try await store.learn(near(0, seed), startedAt: .now) }
        #expect(try await VoiceProfileStore(accountDirectory: directory).profile().trustedMean != nil)
        #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)

        try await store.forget(learnedBefore: .now.addingTimeInterval(1))
        #expect(try await VoiceProfileStore(accountDirectory: directory).profile().samples.isEmpty)
        #expect(try await store.profile().trustedMean == nil)

        try Data(#"{"modelVersion":"an-older-model","createdAt":0,"exemplars":[]}"#.utf8).write(to: file)
        #expect(try await VoiceProfileStore(accountDirectory: directory).profile().modelVersion == SpeakerModel.version)
    }

    @Test func anUnreadableProfileIsReportedOnceAndLearnedAgain() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"format":2,"modelVersion":"\#(SpeakerModel.version)"}"#.utf8).write(to: directory.appending(path: "VoiceProfile.json"))

        let store = VoiceProfileStore(accountDirectory: directory)
        await #expect(throws: VoiceFilterError.profileUnreadable) { try await store.profile() }
        #expect(try await store.profile().samples.isEmpty)
        try await store.learn(near(0, 0), startedAt: .now)
        #expect(try await VoiceProfileStore(accountDirectory: directory).profile().samples.count == 1)
    }

    @Test func forgettingAnUnreadableProfileIsRemembered() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("damaged".utf8).write(to: directory.appending(path: "VoiceProfile.json"))
        let forgottenAt = Date(timeIntervalSinceReferenceDate: 800_000_000)
        await #expect(throws: VoiceFilterError.profileUnreadable) {
            try await VoiceProfileStore(accountDirectory: directory).forget(learnedBefore: forgottenAt)
        }
        #expect(try await VoiceProfileStore(accountDirectory: directory).profile().forgottenAt == forgottenAt)
    }

    @Test func aDamagedProfileKeepsItsForgetDate() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"format":2,"modelVersion":"\#(SpeakerModel.version)","forgottenAt":800000000,"samples":[{"embedding":{}}]}"#.utf8)
            .write(to: directory.appending(path: "VoiceProfile.json"))
        await #expect(throws: VoiceFilterError.profileUnreadable) { try await VoiceProfileStore(accountDirectory: directory).profile() }
        #expect(try await VoiceProfileStore(accountDirectory: directory).profile().forgottenAt == Date(timeIntervalSinceReferenceDate: 800_000_000))
    }

    @Test func aForgetOnAnotherDeviceClearsTheProfileAndEarlierDictationsTeachNothing() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VoiceProfileStore(accountDirectory: directory)
        let started = Date.now
        for seed in 0..<5 { try await store.learn(near(0, seed), startedAt: started) }
        try await store.forget(learnedBefore: started.addingTimeInterval(-60))
        #expect(try await store.profile().trustedMean != nil)

        let forgottenAt = Date.now.addingTimeInterval(1)
        try await store.forget(learnedBefore: forgottenAt)
        #expect(try await store.profile().trustedMean == nil)
        try await store.learn(near(0, 5), startedAt: started)
        #expect(try await store.profile().samples.isEmpty)
        try await store.learn(near(0, 6), startedAt: forgottenAt.addingTimeInterval(1))
        #expect(try await VoiceProfileStore(accountDirectory: directory).profile().samples.count == 1)
    }
}

extension VoiceHistoryRecording {
    fileprivate init(startedAt: Date, finishedAt: Date, transcript: String = "Synthetic.", pcm16: @escaping @Sendable () async throws -> Data) {
        self.init(id: UUID(), startedAt: startedAt, finishedAt: finishedAt, transcripts: [transcript], linesAreSpeakerTurns: true, pcm16: pcm16)
    }

    fileprivate static func unavailable(startedAt: Date) -> Self {
        Self(startedAt: startedAt, finishedAt: startedAt + 30) { throw CocoaError(.fileNoSuchFile) }
    }

    fileprivate static func quiet(startedAt: Date) -> Self {
        Self(startedAt: startedAt, finishedAt: startedAt + 30) { Data(count: 64_000) }
    }
}

@Suite("Voice history")
struct VoiceHistoryTests {
    private static let start = Date(timeIntervalSinceReferenceDate: 1_000)

    private func recording(_ names: [String], at offset: TimeInterval, seconds: TimeInterval = 30,
                           transcript: String = "Synthetic.") throws -> VoiceHistoryRecording {
        var samples: [Float] = []
        for name in names { samples += try SpeakerFixtures.speech(name) + SpeakerFixtures.silence }
        let pcm = SpeakerFixtures.pcm16(samples)
        return VoiceHistoryRecording(startedAt: Self.start + offset, finishedAt: Self.start + offset + seconds, transcript: transcript) { pcm }
    }

    private func store() -> (VoiceProfileStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        return (VoiceProfileStore(accountDirectory: directory), directory)
    }

    @Test func fiveRecordingsOfOneVoiceReplaceAnUntrustedProfile() async throws {
        let (store, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await store.learn(axis(1), startedAt: .now)
        let mine = try (0..<5).map { try recording(["en-short-long-rushed"], at: Double($0) * 100) }
        let others = [
            try recording(["en-teen-note", "en-landlord-email"], at: 550),
            .unavailable(startedAt: Self.start + 560),
            try recording(["en-short-long-rushed"], at: 570, seconds: 200),
            try recording(["en-short-long-rushed"], at: 580, seconds: 4),
            try recording(["en-short-long-rushed"], at: 590, transcript: "One voice.\nAnother voice."),
            try recording(["en-short-long-rushed"], at: 600, transcript: "[music]"),
        ]

        let history = try #require(try await store.learn(from: mine + others))
        #expect(history.checked == 7 && history.unavailable == 1 && history.learned == 5)
        let profile = try await store.profile()
        #expect(profile.isTrusted && profile.samples.count == 6 && profile.samples.first?.startedAt == Self.start)
        #expect(try await store.learn(from: mine) == nil)

        try await store.forget(learnedBefore: Self.start + 150)
        #expect(try await !store.profile().isTrusted)
        #expect(try await store.learn(from: mine) == nil)
    }

    @Test func unavailableRecordingsCountAgainstTheVoiceUntilTheyAreHeard() async throws {
        let (store, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }
        let older = try (0..<5).map { try recording(["en-short-long-rushed"], at: Double($0) * 100) }
        let newer = try (5..<15).map { try recording(["en-teen-note"], at: Double($0) * 100) }
        let missing = (12..<15).map { VoiceHistoryRecording.unavailable(startedAt: Self.start + Double($0) * 100) }

        let partial = try #require(try await store.learn(from: older + newer.prefix(7) + missing))
        #expect(partial.learned == 12 && partial.unavailable == 3)
        #expect(try await !store.profile().isTrusted)

        _ = try await store.learn(from: older + newer)
        let profile = try await store.profile()
        let voice = try #require(profile.trustedMean)
        #expect(voice.similarity(to: profile.samples[14].embedding) > 0.9 && voice.similarity(to: profile.samples[0].embedding) < 0.5)
    }

    @Test func aFruitlessSearchRepeatsAfterFiveMoreRecordings() async throws {
        let (store, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await store.learn(axis(1), startedAt: .now)
        let quiet = [.unavailable(startedAt: Self.start)] + (1..<12).map { VoiceHistoryRecording.quiet(startedAt: Self.start + Double($0) * 100) }
        #expect(try await store.learn(from: Array(quiet.prefix(4))) == nil)
        #expect(try await store.learn(from: Array(quiet.prefix(6)))?.checked == 6)
        #expect(try await store.learn(from: Array(quiet.prefix(10))) == nil)
        #expect(try await VoiceProfileStore(accountDirectory: directory).learn(from: Array(quiet.prefix(11)))?.checked == 11)
        #expect(try await store.profile().samples.map(\.embedding) == [axis(1)])
    }

    @Test func aLibraryThatCannotBeReadIsSearchedAgain() async throws {
        let (store, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }
        let offline = (0..<6).map { VoiceHistoryRecording.unavailable(startedAt: Self.start + Double($0) * 100) }
        for _ in 0..<2 {
            let history = try #require(try await store.learn(from: offline))
            #expect(history.checked == 6 && history.unavailable == 6 && !history.isComplete)
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test func aForgetDuringTheSearchDiscardsWhatItHeard() async throws {
        let (store, directory) = store()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pcm = SpeakerFixtures.pcm16(try SpeakerFixtures.speech("en-short-long-rushed"))
        let recordings = (0..<5).map { index in
            VoiceHistoryRecording(startedAt: Self.start + Double(index) * 100, finishedAt: Self.start + Double(index) * 100 + 30) {
                if index == 0 { try await store.forget(learnedBefore: Self.start + 250) }
                return pcm
            }
        }
        #expect(try await store.learn(from: recordings)?.learned == 5)
        #expect(try await !store.profile().isTrusted)
    }
}
