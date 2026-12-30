import Foundation
import os
import SpeechKit
import Testing
@testable import SpeakerRecognition

private actor Signal {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

@Suite("Voice check", .serialized)
struct VoiceCheckTests {
    private static let trustedProfile = Task {
        var profile = VoiceProfile(modelVersion: SpeakerEmbedder.modelVersion, createdAt: .now)
        let embedding = try await SpeakerFixtures.embedder().embedding(of: SpeakerFixtures.speech("en-teen-note"))
        for _ in 0..<15 { profile.learn(embedding) }
        return profile
    }

    private static func mixedAudio() throws -> Data {
        var samples: [Float] = []
        for name in ["en-teen-note", "en-landlord-email"] {
            samples += try SpeakerFixtures.speech(name) + SpeakerFixtures.silence
        }
        return SpeakerFixtures.pcm16(samples)
    }

    private static let mixedRecording = Task {
        let profile = try await trustedProfile.value
        let watch = VoiceWatch(modelURL: try SpeakerFixtures.modelURL(), ownVoice: profile.trustedMean)
        watch.append(try mixedAudio())
        watch.finish()
        let recording = try await watch.recording
        try #require(recording.requestsLabels)
        return recording
    }

    private static func mixedWatch() -> VoiceWatch {
        VoiceWatch(listening: Task { try await mixedRecording.value })
    }

    private static let shortRemark = Task {
        let own = try SpeakerFixtures.speech("en-short-long-rushed")
        let remark = Array(try SpeakerFixtures.speech("en-teen-note").prefix(16_000))
        var profile = VoiceProfile(modelVersion: SpeakerEmbedder.modelVersion, createdAt: .now)
        let embedding = try await SpeakerFixtures.embedder().embedding(of: own)
        for _ in 0..<15 { profile.learn(embedding) }
        let remarkStart = Duration.seconds(Double(own.count + 4_800 + 5_120) / 16_000)
        let phrases = [
            SpeakerPhrase(speaker: 0, text: "Mine.", words: [.zero ..< .seconds(Double(own.count) / 16_000)]),
            SpeakerPhrase(speaker: 1, text: "Okay.", words: [remarkStart ..< remarkStart + .milliseconds(560)]),
        ]
        let pcm16 = SpeakerFixtures.pcm16(own + [Float](repeating: 0, count: 4_800) + remark + SpeakerFixtures.silence)
        return (pcm16: pcm16, phrases: phrases, profile: profile)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSlowReplyWithinTheCallerBudgetIsKeptAndTimed() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let requested = Signal(), timerStarted = Signal(), releaseFetch = Signal(), releaseTimer = Signal()
        let now = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let failures = OSAllocatedUnfairLock(initialState: 0)
        let clock = VoiceCheckClock(now: { now.withLock { $0 } }, sleep: { _ in
            await timerStarted.open()
            await releaseTimer.wait()
        })
        let profile = try await Self.trustedProfile.value
        let check = VoiceCheck(voice: OwnVoice(embedding: profile.trustedMean, store: VoiceProfileStore(accountDirectory: directory), startedAt: .now),
                                  onFailure: { _, _ in failures.withLock { $0 += 1 } },
                                  watch: Self.mixedWatch(), clock: clock)
        await check.finish { _ in
            await requested.open()
            await releaseFetch.wait()
            return []
        }
        await requested.wait()
        let delivery = Task { try await check.resolve(everyone: "Everyone.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(3)) }
        await timerStarted.wait()
        now.withLock { $0 = $0.advanced(by: .milliseconds(2_200)) }
        await releaseFetch.open()
        let result = try await delivery.value
        #expect(result.text == "Everyone." && result.outcome.path == .keptEveryone)
        #expect(result.labelledReplyTime == .milliseconds(2_200))
        #expect(failures.withLock { $0 } == 0)
        await releaseTimer.open()
        await check.cancel()
    }

    private struct PendingCheck {
        let check: VoiceCheck
        let store: VoiceProfileStore
        let settle: Signal
        let registered: Signal
        let fireTimer: Signal
        let fetched: OSAllocatedUnfairLock<Int>
        let sleeps: OSAllocatedUnfairLock<[ContinuousClock.Instant]>
        let now: OSAllocatedUnfairLock<ContinuousClock.Instant>

        func resolving(waitingUpTo budget: Duration, waits: Bool = true) async -> Task<VoiceCheckResult, any Error>? {
            let delivery = Task { [check, registered] in
                defer { Task { await registered.open() } }
                return try await check.resolve(everyone: "Everyone.", linesAreSpeakerTurns: true, waitingUpTo: budget)
            }
            await registered.wait()
            guard sleeps.withLock({ !$0.isEmpty }) == waits else {
                Issue.record(waits ? "resolve delivered before waiting for the pending check" : "resolve waited on a spent budget")
                await release()
                return nil
            }
            return delivery
        }

        func release() async {
            await settle.open()
            await fireTimer.open()
        }
    }

    private func pendingCheck(directory: URL) async throws -> PendingCheck {
        let profile = try await Self.trustedProfile.value
        let recording = try await Self.mixedRecording.value
        let settle = Signal(), registered = Signal(), fireTimer = Signal()
        let now = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let sleeps = OSAllocatedUnfairLock<[ContinuousClock.Instant]>(initialState: [])
        let watch = VoiceWatch(listening: Task {
            await settle.wait()
            return recording
        })
        let store = VoiceProfileStore(accountDirectory: directory)
        let clock = VoiceCheckClock(now: { now.withLock { $0 } }, sleep: { deadline in
            sleeps.withLock { $0.append(deadline) }
            await registered.open()
            await fireTimer.wait()
        })
        let check = VoiceCheck(voice: OwnVoice(embedding: profile.trustedMean, store: store, startedAt: .now),
                               onFailure: { _, _ in Issue.record("Unexpected failure") }, watch: watch, clock: clock)
        let fetched = OSAllocatedUnfairLock(initialState: 0)
        await check.finish { _ in
            fetched.withLock { $0 += 1 }
            return []
        }
        return PendingCheck(check: check, store: store, settle: settle, registered: registered, fireTimer: fireTimer,
                            fetched: fetched, sleeps: sleeps, now: now)
    }

    @Test(.timeLimit(.minutes(1)))
    func aWatcherSettlingWithinTheBudgetRequestsLabelsUnderTheSameDeadline() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pending = try await pendingCheck(directory: directory)
        let start = pending.now.withLock { $0 }
        guard let delivery = await pending.resolving(waitingUpTo: .seconds(3)) else { return }
        await #expect(throws: CancellationError.self) {
            try await pending.check.resolve(everyone: "Second.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(3))
        }
        await pending.settle.open()
        let result = try await delivery.value
        #expect(result.text == "Everyone." && result.outcome.path == .keptEveryone && result.labelRequest == .watcher)
        #expect(pending.fetched.withLock { $0 } == 1 && pending.sleeps.withLock { $0 } == [start.advanced(by: .seconds(3))])
        await pending.release()
        await pending.check.cancel()
    }

    enum DeadlineOrder: CaseIterable { case timerBeforeWatcher, watcherBeforeTimer }

    @Test(.timeLimit(.minutes(1)), arguments: DeadlineOrder.allCases)
    func aWatcherStillCheckingAtTheDeadlineKeepsEveryoneWithoutLabels(order: DeadlineOrder) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pending = try await pendingCheck(directory: directory)
        guard let delivery = await pending.resolving(waitingUpTo: .seconds(3)) else { return }
        pending.now.withLock { $0 = $0.advanced(by: .seconds(3)) }
        switch order {
        case .timerBeforeWatcher: await pending.fireTimer.open()
        case .watcherBeforeTimer: await pending.settle.open()
        }
        let result = try await delivery.value
        await pending.release()
        await pending.check.checking?.value
        #expect(result.text == "Everyone." && result.outcome.path == .undecided && result.labelRequest == nil)
        #expect(pending.fetched.withLock { $0 } == 0)
        await pending.check.cancel()
    }

    @Test(.timeLimit(.minutes(1)), arguments: DeadlineOrder.allCases)
    func retiringTheStoreWhileWaitingCancelsTheResolution(order: DeadlineOrder) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pending = try await pendingCheck(directory: directory)
        guard let delivery = await pending.resolving(waitingUpTo: .seconds(3)) else { return }
        pending.store.retire()
        switch order {
        case .timerBeforeWatcher: await pending.fireTimer.open()
        case .watcherBeforeTimer: await pending.settle.open()
        }
        await #expect(throws: CancellationError.self) { try await delivery.value }
        await pending.release()
        #expect(pending.fetched.withLock { $0 } == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func aSpentBudgetDeliversAPendingCheckWithoutWaiting() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pending = try await pendingCheck(directory: directory)
        guard let delivery = await pending.resolving(waitingUpTo: .zero, waits: false) else { return }
        let result = try await delivery.value
        await pending.release()
        await pending.check.checking?.value
        #expect(result.text == "Everyone." && result.outcome.path == .undecided)
        #expect(pending.fetched.withLock { $0 } == 0 && pending.sleeps.withLock { $0 }.isEmpty)
        await pending.check.cancel()
    }

    @Test(.timeLimit(.minutes(1)), arguments: [4.1, 5.0], [1, 2])
    func labelledMixedSpeechNeverTeachesTheProfile(ownSeconds: Double, labelCount: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let own = try SpeakerFixtures.continuousSpeech("en-teen-note")
        let other = try SpeakerFixtures.continuousSpeech("en-landlord-email")
        let embedding = try await SpeakerFixtures.embedder().embedding(of: own)
        let store = VoiceProfileStore(accountDirectory: directory)
        for _ in 0..<15 { try await store.learn(embedding, startedAt: .now) }
        let before = try await store.profile()
        #expect(before.isTrusted)
        let samples = Array(other.prefix(64_000)) + Array(own.prefix(Int(ownSeconds * 16_000)))
        let split = 4_000
        let end = samples.count * 1_000 / 16_000
        let phrases = labelCount == 1 ? [
            SpeakerPhrase(speaker: 0, text: "First. Second.", words: [.zero ..< .milliseconds(end)]),
        ] : [
            SpeakerPhrase(speaker: 0, text: "First.", words: [.zero ..< .milliseconds(split)]),
            SpeakerPhrase(speaker: 1, text: "Second.", words: [.milliseconds(split) ..< .milliseconds(end)]),
        ]
        let requested = Signal()
        var check: VoiceCheck? = try VoiceCheck(voice: OwnVoice(embedding: before.trustedMean, store: store, startedAt: .now),
                                               onFailure: { _, _ in Issue.record("Unexpected failure") })
        weak let released = check
        check!.append(SpeakerFixtures.pcm16(samples))
        await check!.finish { _ in
            await requested.open()
            return phrases
        }
        await requested.wait()
        let result = try await check!.resolve(everyone: "First. Second.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(5))
        #expect(result.outcome.labelCount == labelCount)
        if labelCount == 1 { #expect(result.outcome.droppedCount == 0) }
        await check!.cancel()
        check = nil
        while released != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(try await store.profile() == before)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationDuringStoredWatcherFailureThrows() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let profile = try await Self.trustedProfile.value
        let watch = VoiceWatch(modelURL: directory.appendingPathComponent("missing.mlmodelc"), ownVoice: profile.trustedMean)
        let caller = OSAllocatedUnfairLock<Task<VoiceCheckResult, any Error>?>(initialState: nil)
        let failures = OSAllocatedUnfairLock(initialState: 0)
        let check = VoiceCheck(voice: OwnVoice(embedding: profile.trustedMean, store: VoiceProfileStore(accountDirectory: directory), startedAt: .now),
                               onFailure: { _, _ in
            failures.withLock { $0 += 1 }
            caller.withLock { $0 }?.cancel()
        }, watch: watch, clock: .continuous)
        await check.finish { _ in [] }
        await check.checking?.value
        let start = Signal()
        let resolving = Task {
            await start.wait()
            return try await check.resolve(everyone: "Everyone.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(2))
        }
        caller.withLock { $0 = resolving }
        await start.open()
        await #expect(throws: CancellationError.self) { try await resolving.value }
        #expect(failures.withLock { $0 } == 1)
        await check.cancel()
    }

    @Test(.timeLimit(.minutes(1)))
    func theDeadlineDoesNotJoinAnUncooperativeFetchAndLateLabelsCannotChangeDelivery() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let requested = Signal(), timerStarted = Signal(), fireTimer = Signal(), releaseFetch = Signal()
        let now = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let failures = OSAllocatedUnfairLock<[VoiceFilterError]>(initialState: [])
        let store = VoiceProfileStore(accountDirectory: directory)
        let clock = VoiceCheckClock(now: { now.withLock { $0 } }, sleep: { _ in
            await timerStarted.open()
            await fireTimer.wait()
        })
        let profile = try await Self.trustedProfile.value
        let check = VoiceCheck(voice: OwnVoice(embedding: profile.trustedMean, store: store, startedAt: .now), onFailure: { _, failure in
            if let error = failure as? VoiceFilterError { failures.withLock { $0.append(error) } }
        }, watch: Self.mixedWatch(), clock: clock)
        await check.finish { _ in
            await requested.open()
            await releaseFetch.wait()
            return [SpeakerPhrase(speaker: 0, text: "Late.", words: [])]
        }
        await requested.wait()
        let resultTask = Task { try await check.resolve(everyone: "Everyone.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(2)) }
        await timerStarted.wait()
        now.withLock { $0 = $0.advanced(by: .seconds(2)) }
        await fireTimer.open()
        let result = try await resultTask.value
        #expect(result.text == "Everyone." && result.everyone == "Everyone.")
        #expect(result.outcome.path == .failed && result.labelledReplyTime == .seconds(2))
        #expect(failures.withLock { $0 } == [.deadlineExceeded])
        await releaseFetch.open()
        let repeated = try await check.resolve(everyone: "Replacement.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(2))
        #expect(repeated.text == result.text && repeated.labelledReplyTime == result.labelledReplyTime)
        await check.cancel()
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellationSilencesALateReplyAndRetirementBlocksLearning() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let requested = Signal(), timerStarted = Signal(), release = Signal()
        let failures = OSAllocatedUnfairLock(initialState: 0)
        let store = VoiceProfileStore(accountDirectory: directory)
        let profile = try await Self.trustedProfile.value
        let check = VoiceCheck(voice: OwnVoice(embedding: profile.trustedMean, store: store, startedAt: .now),
                                  onFailure: { _, _ in failures.withLock { $0 += 1 } },
                                  watch: Self.mixedWatch(),
                                  clock: VoiceCheckClock(now: { .now }, sleep: { _ in
            await timerStarted.open()
            await release.wait()
        }))
        await check.finish { _ in
            await requested.open()
            await release.wait()
            throw VoiceFilterError.voicesUnavailable
        }
        await requested.wait()
        let result = Task { try await check.resolve(everyone: "Everyone.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(2)) }
        await timerStarted.wait()
        await check.cancel()
        await #expect(throws: CancellationError.self) { try await result.value }
        await release.open()
        #expect(failures.withLock { $0 } == 0)
        store.retire()
        try await store.learn(SpeakerEmbedding(normalizing: [1, 0]), startedAt: .now)
        #expect(try await store.profile().samples.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func cancellingAfterDeliveryStillLearnsTheRecording() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VoiceProfileStore(accountDirectory: directory)
        let failures = OSAllocatedUnfairLock(initialState: 0)
        let check = try VoiceCheck(voice: await store.voice(startedAt: .now),
                                  onFailure: { _, _ in failures.withLock { $0 += 1 } })
        check.append(SpeakerFixtures.pcm16(try SpeakerFixtures.speech("en-developer-message")))
        await check.finish { _ in throw VoiceFilterError.voicesUnavailable }
        let result = try await check.resolve(everyone: "Everyone.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(2))
        await check.cancel()
        while try await store.profile().samples.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(result.text == "Everyone." && result.outcome.path == .undecided)
        #expect(try await store.profile().samples.count == 1)
        #expect(failures.withLock { $0 } == 0)
    }

    @Test(arguments: [[], [SpeakerPhrase(speaker: 0, text: "Relabelled.", words: [.zero ..< .milliseconds(100)])]])
    func batchDoubtPreservesTheCallersOriginal(phrases: [SpeakerPhrase]) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VoiceProfileStore(accountDirectory: directory)
        let result = await VoiceCheck.filter(pcm16: Data(repeating: 0, count: 32_000), phrases: phrases,
                                            everyone: "Original transcript.", linesAreSpeakerTurns: true,
                                            voice: OwnVoice(embedding: try await Self.trustedProfile.value.trustedMean, store: store, startedAt: .now),
                                            onFailure: { _, _ in Issue.record("Unexpected failure") })
        #expect(result.text == "Original transcript." && result.everyone == "Original transcript.")
        #expect(result.outcome.path == .keptEveryone && result.outcome.droppedCount == 0)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        (true, "Mine.", VoiceFilterOutcome.Path.filtered),
        (false, "Mine.\nOkay.", .keptEveryone),
    ] as [(Bool, String, VoiceFilterOutcome.Path)])
    func batchFilteringDropsAShortRemarkOnlyAtASpeakerTurn(linesAreSpeakerTurns: Bool, text: String, path: VoiceFilterOutcome.Path) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try await Self.shortRemark.value
        let result = await VoiceCheck.filter(pcm16: fixture.pcm16, phrases: fixture.phrases, everyone: "Mine.\nOkay.",
                                            linesAreSpeakerTurns: linesAreSpeakerTurns, voice: OwnVoice(embedding: fixture.profile.trustedMean, store: VoiceProfileStore(accountDirectory: directory), startedAt: .now),
                                            onFailure: { _, _ in Issue.record("Unexpected failure") })
        #expect(result.text == text && result.everyone == "Mine.\nOkay." && result.outcome.path == path)
        #expect(result.labelRequest == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func filteringThroughThePublicCheckDropsAnotherSyntheticVoice() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let own = try SpeakerFixtures.speech("en-short-long-rushed")
        let other = try SpeakerFixtures.speech("en-teen-note")
        let embedder = try SpeakerFixtures.embedder()
        let embedding = try await embedder.embedding(of: own)
        var profile = VoiceProfile(modelVersion: SpeakerEmbedder.modelVersion, createdAt: .now)
        for _ in 0..<15 { profile.learn(embedding) }
        let store = VoiceProfileStore(accountDirectory: directory)
        let check = try VoiceCheck(voice: OwnVoice(embedding: profile.trustedMean, store: store, startedAt: .now),
                                  onFailure: { _, _ in Issue.record("Unexpected failure") })
        let requested = Signal()
        let pcm16 = SpeakerFixtures.pcm16(own + SpeakerFixtures.silence + other + SpeakerFixtures.silence)
        for offset in stride(from: 0, to: pcm16.count, by: 3_200) {
            check.append(pcm16.subdata(in: offset..<min(offset + 3_200, pcm16.count)))
        }
        let otherStart = Duration.seconds(Double(own.count + 16_000) / 16_000)
        let phrases = [
            SpeakerPhrase(speaker: 0, text: "Mine.", words: [.zero ..< .seconds(Double(own.count) / 16_000)]),
            SpeakerPhrase(speaker: 1, text: "Other.", words: [otherStart ..< otherStart + .seconds(Double(other.count) / 16_000)]),
        ]
        await check.finish { audio in
            #expect(await audio.data() == pcm16)
            await requested.open()
            return phrases
        }
        await requested.wait()
        let result = try await check.resolve(everyone: "Mine. Other.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(5))
        #expect(result.text == "Mine." && result.everyone == "Mine. Other.")
        #expect(result.outcome.path == .filtered && result.outcome.droppedCount == 1 && result.labelRequest == .watcher)
        await check.cancel()
    }

    @Test(.timeLimit(.minutes(1)))
    func aSharedReferenceFiltersWithoutAStoreUntilTheModelChanges() async throws {
        let fixture = try await Self.shortRemark.value
        let shared = try JSONEncoder().encode(#require(fixture.profile.reference))
        let voice = try #require(OwnVoice(try JSONDecoder().decode(OwnVoiceReference.self, from: shared)))
        let result = await VoiceCheck.filter(pcm16: fixture.pcm16, phrases: fixture.phrases, everyone: "Mine.\nOkay.", linesAreSpeakerTurns: true,
                                            voice: voice, onFailure: { _, _ in Issue.record("Unexpected failure") })
        #expect(result.text == "Mine." && result.outcome.path == .filtered)

        let outdated = String(decoding: shared, as: UTF8.self).replacing(SpeakerEmbedder.modelVersion, with: "an-older-model")
        #expect(OwnVoice(try JSONDecoder().decode(OwnVoiceReference.self, from: Data(outdated.utf8))) == nil)
        #expect(VoiceProfile(modelVersion: SpeakerEmbedder.modelVersion, createdAt: .now).reference == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        ("One voice.\nA paragraph.", false, 1),
        ("One voice.\nAnother voice.", true, 0),
        ("[music]", true, 0),
    ] as [(String, Bool, Int)])
    func onlyAOneVoiceTranscriptWithWordsTeachesTheProfile(everyone: String, linesAreSpeakerTurns: Bool, learned: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VoiceProfileStore(accountDirectory: directory)
        var check: VoiceCheck? = try VoiceCheck(voice: await store.voice(startedAt: .now),
                                               onFailure: { _, _ in Issue.record("Unexpected failure") })
        weak let released = check
        check!.append(SpeakerFixtures.pcm16(try SpeakerFixtures.speech("en-developer-message")))
        await check!.finish { _ in
            Issue.record("An untrusted profile must not fetch labels")
            return []
        }
        let result = try await check!.resolve(everyone: everyone, linesAreSpeakerTurns: linesAreSpeakerTurns, waitingUpTo: .seconds(2))
        check = nil
        while released != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(result.text == everyone && result.outcome.path == .undecided)
        #expect(try await store.profile().samples.count == learned)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        ("Mine.\nOkay.", true, 1, "Mine.", VoiceFilterOutcome.Path.filtered),
        ("Mine.\nOkay.", false, 0, "Mine.\nOkay.", .notHeard),
        ("Mine. Okay.", true, 0, "Mine. Okay.", .notHeard),
    ] as [(String, Bool, Int, String, VoiceFilterOutcome.Path)])
    func aSpeakerTurnInTheTranscriptFetchesLabelsAndDropsAShortRemark(everyone: String, linesAreSpeakerTurns: Bool, fetches: Int,
                                                                     text: String, path: VoiceFilterOutcome.Path) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = try await Self.shortRemark.value
        let phrases = fixture.phrases
        let fetched = OSAllocatedUnfairLock(initialState: 0)
        let store = VoiceProfileStore(accountDirectory: directory)
        var check: VoiceCheck? = try VoiceCheck(voice: OwnVoice(embedding: fixture.profile.trustedMean, store: store, startedAt: .now),
                                               onFailure: { _, _ in Issue.record("Unexpected failure") })
        weak let released = check
        check!.append(fixture.pcm16)
        await check!.finish { _ in
            fetched.withLock { $0 += 1 }
            return phrases
        }
        await check!.checking?.value
        #expect(fetched.withLock { $0 } == 0)
        let result = try await check!.resolve(everyone: everyone, linesAreSpeakerTurns: linesAreSpeakerTurns, waitingUpTo: .seconds(5))
        #expect(result.text == text && result.everyone == everyone && result.outcome.path == path)
        #expect(result.outcome.droppedCount == fetches && fetched.withLock { $0 } == fetches)
        #expect(result.labelRequest == (fetches == 1 ? .transcript : nil))
        check = nil
        while released != nil { try await Task.sleep(for: .milliseconds(10)) }
        if fetches == 1 { #expect(try await store.profile().samples.isEmpty) }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        ("One voice.", nil, true),
        ("[music]", nil, false),
        ("One voice.\nAnother voice.", VoiceLabelRequest.transcript, false),
    ] as [(String, VoiceLabelRequest?, Bool)])
    func aTrustedProfileLearnsOnlyFromAOneVoiceTranscriptWithWords(everyone: String, labelRequest: VoiceLabelRequest?,
                                                                   learns: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let own = try SpeakerFixtures.speech("en-developer-message")
        let embedding = try await SpeakerFixtures.embedder().embedding(of: own)
        let store = VoiceProfileStore(accountDirectory: directory)
        for _ in 0..<15 { try await store.learn(embedding, startedAt: .now) }
        let before = try await store.profile()
        #expect(before.isTrusted)
        var check: VoiceCheck? = try VoiceCheck(voice: OwnVoice(embedding: before.trustedMean, store: store, startedAt: .now),
                                               onFailure: { _, _ in Issue.record("Unexpected failure") })
        weak let released = check
        check!.append(SpeakerFixtures.pcm16(own))
        let oneSpeaker = [SpeakerPhrase(speaker: 0, text: "One voice.", words: [.zero ..< .seconds(Double(own.count) / 16_000)])]
        await check!.finish { _ in oneSpeaker }
        await check!.checking?.value
        let result = try await check!.resolve(everyone: everyone, linesAreSpeakerTurns: true, waitingUpTo: .seconds(5))
        check = nil
        while released != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(result.labelRequest == labelRequest && result.text == everyone)
        #expect(result.outcome.path == (labelRequest == nil ? .notHeard : .keptEveryone))
        #expect((try await store.profile() != before) == learns)
    }

    @Test(.timeLimit(.minutes(1)))
    func anOverLimitRecordingNeverFetchesLabels() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VoiceProfileStore(accountDirectory: directory)
        let check = try VoiceCheck(voice: OwnVoice(embedding: await Self.trustedProfile.value.trustedMean, store: store, startedAt: .now),
                                  onFailure: { _, _ in Issue.record("Unexpected failure") })
        check.append(Data(repeating: 0, count: (VoiceCheck.maximumSamples + 1) * 2))
        await check.finish { _ in
            Issue.record("An over-limit recording must not fetch labels")
            return []
        }
        await check.checking?.value
        let result = try await check.resolve(everyone: "Original.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(2))
        #expect(result.text == "Original." && result.outcome.path == .tooLong)
        await check.cancel()
    }

    @Test(.timeLimit(.minutes(1)))
    func resolvingWithoutFinishClosesTheWatcherAndReleasesTheCheck() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = VoiceProfileStore(accountDirectory: directory)
        var check: VoiceCheck? = try VoiceCheck(voice: await store.voice(startedAt: .now),
                                               onFailure: { _, _ in Issue.record("Unexpected failure") })
        weak let released = check
        check!.append(SpeakerFixtures.pcm16(try SpeakerFixtures.speech("en-developer-message")))
        let result = try await check!.resolve(everyone: "Original.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(2))
        check = nil
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while released != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(result.text == "Original." && released == nil)
        #expect(try await store.profile().samples.count == 1)
    }

    @Test(.timeLimit(.minutes(1)))
    func timeoutReleasesTheModelWhileAnUncooperativeFetchRemainsSuspended() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let requested = Signal(), timerStarted = Signal(), fireTimer = Signal(), releaseFetch = Signal()
        let now = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let store = VoiceProfileStore(accountDirectory: directory)
        let clock = VoiceCheckClock(now: { now.withLock { $0 } }, sleep: { _ in
            await timerStarted.open()
            await fireTimer.wait()
        })
        func makeCheck() async throws -> (VoiceCheck, ModelLifetime) {
            let profile = try await Self.trustedProfile.value
            let watch = VoiceWatch(modelURL: try SpeakerFixtures.modelURL(), ownVoice: profile.trustedMean)
            let check = VoiceCheck(voice: OwnVoice(embedding: profile.trustedMean, store: store, startedAt: .now), onFailure: { _, _ in }, watch: watch, clock: clock)
            check.append(try Self.mixedAudio())
            await check.finish { _ in
                await requested.open()
                await releaseFetch.wait()
                return []
            }
            return (check, ModelLifetime(model: try await watch.recording.audio.embedder))
        }
        var (check, model) = try await makeCheck() as (VoiceCheck?, ModelLifetime)
        await requested.wait()
        let resultTask = Task { [check = check!] in try await check.resolve(everyone: "Original.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(2)) }
        await timerStarted.wait()
        now.withLock { $0 = $0.advanced(by: .seconds(2)) }
        await fireTimer.open()
        let result = try await resultTask.value
        check = nil
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await model.isReleased) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await model.isReleased)
        #expect(result.text == "Original." && result.outcome.path == .failed)
        await releaseFetch.open()
    }

    enum BoundaryRevocation: CaseIterable { case callerCancelled, storeRetired }

    @Test(.timeLimit(.minutes(1)), arguments: BoundaryRevocation.allCases)
    func aRevocationAtTheDeliveryBoundaryNeverCommitsAResult(revocation: BoundaryRevocation) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let requested = Signal(), timerStarted = Signal(), fireTimer = Signal(), releaseFetch = Signal()
        let now = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let caller = OSAllocatedUnfairLock<Task<VoiceCheckResult, any Error>?>(initialState: nil)
        let store = VoiceProfileStore(accountDirectory: directory)
        let profile = try await Self.trustedProfile.value
        let check = VoiceCheck(voice: OwnVoice(embedding: profile.trustedMean, store: store, startedAt: .now),
                               onFailure: { _, _ in
            switch revocation {
            case .callerCancelled: caller.withLock { $0 }?.cancel()
            case .storeRetired: store.retire()
            }
        },
                               watch: Self.mixedWatch(),
                               clock: VoiceCheckClock(now: { now.withLock { $0 } }, sleep: { _ in
            await timerStarted.open()
            await fireTimer.wait()
        }))
        await check.finish { _ in
            await requested.open()
            await releaseFetch.wait()
            return []
        }
        await requested.wait()
        let resultTask = Task { try await check.resolve(everyone: "Original.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(2)) }
        caller.withLock { $0 = resultTask }
        await timerStarted.wait()
        now.withLock { $0 = $0.advanced(by: .seconds(2)) }
        await fireTimer.open()
        await #expect(throws: CancellationError.self) { try await resultTask.value }
        await #expect(throws: CancellationError.self) {
            try await check.resolve(everyone: "Again.", linesAreSpeakerTurns: true, waitingUpTo: .seconds(2))
        }
        await releaseFetch.open()
    }

}

private actor ModelLifetime {
    private weak var model: SpeakerEmbedder?

    init(model: SpeakerEmbedder) { self.model = model }

    var isReleased: Bool { model == nil }
}
