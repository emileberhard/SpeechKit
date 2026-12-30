import CloudKit
import Foundation
import Testing
@testable import DictationLibrary

@Suite struct PublicationScheduleTests {
    @Test func releasingTheStoreEndsItsEventStreams() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outcomes: AsyncStream<DictationPublicationOutcome>
        let accounts: AsyncStream<DictationAccountSession?>
        let recent: AsyncStream<Void>
        do {
            let store = try TestSupport.store(directory, cloud: FakeCloud())
            outcomes = await store.publicationOutcomes()
            accounts = await store.accountEvents()
            recent = await store.recentEvents()
        }
        try await TestSupport.bounded(2) {
            for await _ in outcomes { Issue.record("Unexpected publication") }
            for await _ in accounts {}
            for await _ in recent {}
        }
    }

    @Test func delaysDoubleFromTwoSecondsAndCapAtFiveMinutes() {
        let steady = PublicationSchedule(sleep: { _ in }, jitter: { 1 }, networkPaths: { AsyncStream { $0.finish() } })
        #expect((0..<9).map(steady.delay(attempt:)) == [2, 4, 8, 16, 32, 64, 128, 256, 300].map(Duration.seconds))
        let high = PublicationSchedule(sleep: { _ in }, jitter: { 1.5 }, networkPaths: { AsyncStream { $0.finish() } })
        #expect(high.delay(attempt: 0) == .seconds(3))
        #expect(high.delay(attempt: 7) == .seconds(300))
        #expect(high.delay(attempt: 1_000) == .seconds(300))
    }

    @Test func failedPassesRetryWithBackoffThatNewWorkAndSuccessReset() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleeper = ManualSleeper()
        let network = AsyncStream<Bool>.makeStream()
        let schedule = PublicationSchedule(sleep: { try await sleeper.sleep($0) }, jitter: { 1 }, networkPaths: { network.stream })
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try TestSupport.store(directory, cloud: cloud, schedule: schedule)
        _ = try await store.refresh()
        var outcomes = await store.publicationOutcomes().makeAsyncIterator()
        let plan = try await store.makePlan(context: .chat, capabilities: TestSupport.capabilities())
        let capture = try await TestSupport.capture(store: store, plan: plan, seconds: 0.2)

        await cloud.failCreates(CKError(.networkFailure))
        await #expect(throws: DictationLibraryError.cloudFailure(domain: CKErrorDomain, code: CKError.networkFailure.rawValue)) { try await store.publishPending() }
        let first = try #require(await outcomes.next())
        #expect(first.trigger == .request)
        #expect(first.error == .cloudFailure(domain: CKErrorDomain, code: CKError.networkFailure.rawValue))
        #expect(first.nextAttempt == .seconds(2))
        #expect(try await sleeper.waitForRequests(1) == [.seconds(2)])

        sleeper.releaseAll()
        let second = try #require(await outcomes.next())
        #expect(second.trigger == .retry)
        #expect(second.nextAttempt == .seconds(4))

        await cloud.failCreates(CKError(.serviceUnavailable, userInfo: [CKErrorRetryAfterKey: 420.0]))
        _ = try await sleeper.waitForRequests(2)
        sleeper.releaseAll()
        let throttled = try #require(await outcomes.next())
        #expect(throttled.trigger == .retry)
        #expect(throttled.nextAttempt == .seconds(420))
        await store.networkPathChanged(satisfied: false)
        await store.networkPathChanged(satisfied: true)

        let writer = try await store.beginCapture(plan: plan)
        let audio = TestSupport.buffer(seconds: 0.2)
        try writer.configure(format: audio.format)
        writer.append(audio)
        let secondCapture = try await writer.finish()

        await cloud.failCreates(CKError(.networkFailure))
        _ = try await sleeper.waitForRequests(3)
        sleeper.releaseAll()
        let afterServerWait = try #require(await outcomes.next())
        #expect(afterServerWait.trigger == .retry)
        #expect(afterServerWait.nextAttempt == .seconds(2))

        network.continuation.yield(false)
        network.continuation.yield(true)
        let restored = try #require(await outcomes.next())
        #expect(restored.trigger == .networkRestored)
        #expect(restored.nextAttempt == .seconds(4))

        await cloud.failCreates(nil)
        _ = try await sleeper.waitForRequests(5)
        sleeper.releaseAll()
        let recovered = try #require(await outcomes.next())
        #expect(recovered.trigger == .retry)
        #expect(recovered.error == nil)
        #expect(recovered.nextAttempt == nil)
        #expect(recovered.status?.pendingCaptureCount == 0)
        let names = await cloud.records.keys
        #expect(names.contains(DictationLibrarySchema.captureName(capture.id)))
        #expect(names.contains(DictationLibrarySchema.captureName(secondCapture.id)))
        let settled = sleeper.requests.count
        await cloud.failCreates(CKError(.networkFailure))
        let next = try await TestSupport.capture(store: store, plan: plan, seconds: 0.2)
        await #expect(throws: DictationLibraryError.cloudFailure(domain: CKErrorDomain, code: CKError.networkFailure.rawValue)) { try await store.publishPending() }
        #expect(try #require(await outcomes.next()).nextAttempt == .seconds(2))
        #expect(try await sleeper.waitForRequests(settled + 1).count == settled + 1)
        await cloud.failCreates(nil)
        sleeper.releaseAll()
        #expect(try #require(await outcomes.next()).status?.pendingCaptureCount == 0)
        #expect(await cloud.records.keys.contains(DictationLibrarySchema.captureName(next.id)))
    }

    @Test func anAccountNotificationReconfirmsAndPublishesWithoutACaller() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleeper = ManualSleeper()
        let schedule = PublicationSchedule(sleep: { try await sleeper.sleep($0) }, jitter: { 1 }, networkPaths: { AsyncStream { _ in } })
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try TestSupport.store(directory, cloud: cloud, schedule: schedule)
        _ = try await store.refresh()
        let lease = try #require(store.accountSession())
        var outcomes = await store.publicationOutcomes().makeAsyncIterator()

        await cloud.failAccount(CKError(.networkUnavailable))
        await store.accountStatusDidChange()
        let unreachable = try #require(await outcomes.next())
        #expect(unreachable.trigger == .accountChange)
        #expect(unreachable.nextAttempt == .seconds(2))
        #expect(store.accountSession() == lease)
        let capture = try await TestSupport.capture(store: store, plan: store.makePlan(context: .prose, capabilities: TestSupport.capabilities()), seconds: 0.2)
        #expect(try await store.ownership(ofCapture: capture.id) == .awaitingVerification)

        await cloud.failAccount(nil)
        _ = try await sleeper.waitForRequests(2)
        sleeper.releaseAll()
        let confirmed = try #require(await outcomes.next())
        #expect(confirmed.trigger == .retry)
        #expect(confirmed.error == nil)
        #expect(confirmed.status?.pendingCaptureCount == 0)
        #expect(store.accountSession() == lease)
        #expect(try await store.ownership(ofCapture: capture.id) == .current)
    }

    @Test func aFailedFirstProfileFetchIsRetriedUntilPlansCarryTheSession() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleeper = ManualSleeper()
        let schedule = PublicationSchedule(sleep: { try await sleeper.sleep($0) }, jitter: { 1 }, networkPaths: { AsyncStream { _ in } })
        let cloud = FakeCloud(profile: TestSupport.profile)
        await cloud.failProfile(true)
        let store = try TestSupport.store(directory, cloud: cloud, schedule: schedule)
        var outcomes = await store.publicationOutcomes().makeAsyncIterator()
        await #expect(throws: DictationLibraryError.cloudFailure(domain: CKErrorDomain, code: CKError.networkUnavailable.rawValue)) { try await store.refresh() }
        let lease = try #require(store.accountSession())
        await #expect(throws: DictationLibraryError.profileUnavailable) { try await store.makePlan(context: .chat, capabilities: TestSupport.capabilities()) }
        #expect(try await sleeper.waitForRequests(1) == [.seconds(2)])

        await cloud.failProfile(false)
        sleeper.releaseAll()
        let retried = try #require(await outcomes.next())
        #expect(retried.trigger == .retry)
        #expect(retried.error == nil)
        #expect(retried.nextAttempt == nil)
        let plan = try await store.makePlan(context: .chat, capabilities: TestSupport.capabilities())
        #expect(plan.accountSession == lease)
    }

    @Test func aCachedProfileServedAfterAFailedFetchIsReplacedByTheRetry() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleeper = ManualSleeper()
        let schedule = PublicationSchedule(sleep: { try await sleeper.sleep($0) }, jitter: { 1 }, networkPaths: { AsyncStream { _ in } })
        let cloud = FakeCloud(profile: TestSupport.profile)
        let store = try TestSupport.store(directory, cloud: cloud, schedule: schedule)
        _ = try await store.refresh()
        var outcomes = await store.publicationOutcomes().makeAsyncIterator()
        var updated = TestSupport.profile
        updated.dictionary = ["Updated"]
        await cloud.setProfile(updated)
        await cloud.failProfile(true)
        #expect(await store.verifiedProfile()?.profile == TestSupport.profile)
        #expect(try await store.refresh()?.profile == TestSupport.profile)
        #expect(await store.verifiedProfile() == nil)
        #expect(try await sleeper.waitForRequests(1) == [.seconds(2)])

        await cloud.failProfile(false)
        sleeper.releaseAll()
        let retried = try #require(await outcomes.next())
        #expect(retried.trigger == .retry)
        #expect(retried.nextAttempt == nil)
        guard case .ready(let snapshot) = await store.profileState() else { Issue.record("profile should be ready"); return }
        #expect(snapshot.profile == updated)
        #expect(try await store.makePlan(context: .chat, capabilities: TestSupport.capabilities()).dictionary == ["Updated"])
    }

    @Test func signedOutAccountsWaitForTheNextNotificationInsteadOfRetrying() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sleeper = ManualSleeper()
        let schedule = PublicationSchedule(sleep: { try await sleeper.sleep($0) }, jitter: { 1 }, networkPaths: { AsyncStream { _ in } })
        let cloud = FakeCloud(account: nil, profile: TestSupport.profile)
        let store = try TestSupport.store(directory, cloud: cloud, schedule: schedule)
        await #expect(throws: DictationLibraryError.accountUnavailable) { try await store.refresh() }
        var outcomes = await store.publicationOutcomes().makeAsyncIterator()
        await store.accountStatusDidChange()
        let signedOut = try #require(await outcomes.next())
        #expect(signedOut.error == .accountUnavailable)
        #expect(signedOut.nextAttempt == nil)
        #expect(sleeper.requests.isEmpty)
    }
}
