import AVFAudio
import CloudKit
import Foundation
import Network
import SpeechKit
import Synchronization

public struct DictationAccountSession: Codable, Equatable, Sendable {
    public let accountIdentifier: String
    public let epoch: UUID
}

public enum DictationProfileState: Equatable, Sendable {
    case unverified
    case unavailable
    case absent
    case ready(DictationProfileSnapshot)
}

private struct AccountChanged: NotificationCenter.AsyncMessage {
    typealias Subject = CKContainer
    static var name: Notification.Name { .CKAccountChanged }
    static func makeMessage(_ notification: Notification) -> Self? { Self() }
}

public struct DictationCaptureFailure: Equatable, Sendable {
    public let captureID: UUID
    public let error: DictationLibraryError
}

public struct DictationPublicationStatus: Equatable, Sendable {
    public let pendingCaptureCount: Int
    public let heldCaptureCount: Int
    public let unverifiedCaptureCount: Int
    public let usedBytes: Int64
    public let capacityBytes: Int64
    public let failures: [DictationCaptureFailure]
    public let recentSharingFailure: DictationLibraryError?
}

public struct DictationPublicationOutcome: Equatable, Sendable {
    public enum Trigger: Equatable, Sendable {
        case request, retry, accountChange, networkRestored
    }

    public let trigger: Trigger
    public let duration: Duration
    public let status: DictationPublicationStatus?
    public let error: DictationLibraryError?
    public let nextAttempt: Duration?
}

struct PublicationSchedule: Sendable {
    static let initialDelay = Duration.seconds(2)
    static let maximumDelay = Duration.seconds(300)

    let sleep: @Sendable (Duration) async throws -> Void
    let jitter: @Sendable () -> Double
    let networkPaths: @Sendable () -> AsyncStream<Bool>

    static let live = PublicationSchedule(
        sleep: { try await Task.sleep(for: $0) },
        jitter: { Double.random(in: 0.5...1.5) },
        networkPaths: {
            AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
                let monitor = Task {
                    for await path in NWPathMonitor() { continuation.yield(path.status == .satisfied) }
                    continuation.finish()
                }
                continuation.onTermination = { _ in monitor.cancel() }
            }
        })

    func delay(attempt: Int) -> Duration {
        min(Self.maximumDelay, Self.initialDelay * pow(2, Double(min(attempt, 16))) * jitter())
    }
}

struct VerifiedAccount: Codable {
    let accountIdentifier: String
    var since: Date?
    var signedOut: Bool?
}

public actor DictationLibraryStore {
    private struct WeakWriter { weak var value: DictationCaptureWriter? }
    private struct Upload {
        let results: Set<String>
        let task: Task<Bool, any Error>
    }
    private let files: LibraryFiles
    private let source: String
    private let cloud: any LibraryCloud
    private let chunkBytes: Int
    private let ownership: FileHandle
    private let capacity: LibraryCapacity
    private static let captureHeadroomBytes: Int64 = 16_384
    private var epoch = UUID()
    private enum Account: Sendable {
        case unknown
        case signedOut
        case unconfirmed(DictationAccountSession)
        case confirmed(DictationAccountSession, profileFetched: Bool)

        var session: DictationAccountSession? {
            switch self {
            case .unknown, .signedOut: nil
            case .unconfirmed(let session), .confirmed(let session, _): session
            }
        }
    }
    private struct Retry: Sendable {
        let id: UUID
        let requestedByServer: Bool
        let task: Task<Void, Never>
    }
    private nonisolated let accountState = Mutex(Account.unknown)
    private var account: Account {
        get { accountState.withLock { $0 } }
        set { accountState.withLock { $0 = newValue } }
    }
    private var session: DictationAccountSession? { account.session }
    private var confirmed: Bool { if case .confirmed = account { true } else { false } }
    private var profileFetched: Bool { if case .confirmed(_, profileFetched: true) = account { true } else { false } }
    private var profile: DictationProfileState = .unverified
    private var profileRevision = UUID()
    private var accountObserver: NotificationCenter.ObservationToken?
    private var observers: [UUID: AsyncStream<DictationAccountSession?>.Continuation] = [:]
    private var recoveries: [UUID: Task<DictationCapture, any Error>] = [:]
    private var writers: [UUID: WeakWriter] = [:]
    private var publishing = false
    private var publishAgain = false { didSet { if publishAgain { resultWait?.cancel() } } }
    private var resultWait: Task<Void, Never>?
    private var uploads: [UUID: Upload] = [:]
    private var postponed: Set<UUID> = []
    private var audioIsSlow = false
    private var journal: DeliveryJournal
    private var receiptGeneration = 0
    private var inFlightRecords: Set<String> = []
    private var earlyResults: [UUID: UUID] = [:]
    private var unsealedResults: [UUID: UUID] = [:]
    private var earlyTask: Task<Void, Never>?
    private let recentGroup: RecentGroup?
    private let recentConfigured: Bool
    private var recentSignal: RecentSignal?
    private var recentObservers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var recentWork: Set<UUID> = []
    private var recentReconcile = false
    private var recentTask: Task<Void, Never>?
    private var recentMaintainedEpoch: UUID?
    private var recentFailure: DictationLibraryError?
    private var readFailures: [String: DictationLibraryError] = [:]
    private var recoveryFailures: [String: DictationLibraryError] = [:]
    private var publishFailures: [String: DictationLibraryError] = [:]
    private var entryFailures: [String: DictationLibraryError] = [:]
    private var reclaimFailures: [String: DictationLibraryError] = [:]
    private var index: [String: CaptureSummary]?
    private var indexLoad: Task<LoadedIndex, any Error>?
    private var staleCaptures: Set<UUID> = []
    private let measurement: Task<Void, any Error>
    private let schedule: PublicationSchedule?
    private let resultWindow: Duration
    private let textWindow: Duration
    private var confirmation = 0
    private var verifiedAccount: VerifiedAccount?
    private var lastVerified: String? { verifiedAccount?.signedOut == true ? nil : verifiedAccount?.accountIdentifier }
    private var retryAttempt = 0
    private var retryAfter: Duration?
    private var retry: Retry?
    private var networkTask: Task<Void, Never>?
    private var networkSatisfied = true
    private var outcomeObservers: [UUID: AsyncStream<DictationPublicationOutcome>.Continuation] = [:]

    public init(directory: URL, source: String, capacityBytes: Int64, containerIdentifier: String, recent: DictationRecentSharing? = nil) throws {
        try self.init(directory: directory, source: source, capacityBytes: capacityBytes, cloud: BoundedCloud(cloud: CloudKitLibraryCloud(containerIdentifier: containerIdentifier)), schedule: .live, resultWindow: .seconds(10), recent: recent)
    }

    init(directory: URL, source: String, capacityBytes: Int64, cloud: any LibraryCloud, chunkBytes: Int = DictationLibrarySchema.chunkBytes, schedule: PublicationSchedule? = nil,
         resultWindow: Duration = .zero, textWindow: Duration = .seconds(5), recent: DictationRecentSharing? = nil, recentGroupContainer: URL? = nil) throws {
        guard capacityBytes > 0, !source.isEmpty else { throw DictationLibraryError.invalidConfiguration }
        recentConfigured = recent != nil
        recentGroup = recent.flatMap { RecentGroup($0, container: recentGroupContainer) }
        let files = LibraryFiles(root: directory)
        self.files = files
        self.source = source
        self.cloud = cloud
        self.chunkBytes = chunkBytes
        self.schedule = schedule
        self.resultWindow = resultWindow
        self.textWindow = textWindow
        try RecordingFileSystem.createProtectedDirectory(directory)
        ownership = try RecordingFileSystem.claim(directory)
        let capacity = LibraryCapacity(limit: capacityBytes)
        self.capacity = capacity
        journal = DeliveryJournal(root: files.root, capacity: capacity)
        measurement = Task { try await Self.measure(files, into: capacity) }
        let verified = try? LibraryFiles.read(VerifiedAccount.self, at: files.root.appending(path: Self.verifiedAccountFile))
        verifiedAccount = verified
        if verified?.signedOut != true, let remembered = verified?.accountIdentifier, let cached = try? LibraryFiles.read(DictationProfileSnapshot.self, at: files.partition(remembered).appending(path: "profile.json")),
           cached.accountIdentifier == remembered {
            profile = .ready(cached)
        }
    }

    deinit {
        for observer in observers.values { observer.finish() }
        for observer in outcomeObservers.values { observer.finish() }
        for observer in recentObservers.values { observer.finish() }
        retry?.task.cancel()
        networkTask?.cancel()
        earlyTask?.cancel()
        recentTask?.cancel()
    }

    @concurrent private static func measure(_ files: LibraryFiles, into capacity: LibraryCapacity) async throws {
        capacity.measured(try files.usedBytes())
    }

    private func measuredCapacity() async throws {
        try await measurement.value
    }

    public nonisolated func accountSession() -> DictationAccountSession? { accountState.withLock { $0.session } }
    public func profileState() -> DictationProfileState { profile }
    public func confirmedSession() -> DictationAccountSession? { confirmed ? session : nil }

    public func accountEvents() -> AsyncStream<DictationAccountSession?> {
        observeAccount()
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            observers[id] = continuation
            continuation.yield(session)
            continuation.onTermination = { [weak self] _ in Task { await self?.removeObserver(id) } }
        }
    }

    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }

    private func observeAccount() {
        if accountObserver == nil {
            accountObserver = NotificationCenter.default.addObserver(of: nil, for: AccountChanged.self) { [weak self] _ in
                await self?.accountStatusDidChange()
            }
        }
        if networkTask == nil, let schedule {
            networkTask = Task { [weak self] in
                for await satisfied in schedule.networkPaths() { await self?.networkPathChanged(satisfied: satisfied) }
            }
        }
    }

    func accountStatusDidChange() {
        confirmation += 1
        account = session.map(Account.unconfirmed) ?? .unknown
        retryAttempt = 0
        recentChanged()
        guard schedule != nil else { return }
        cancelRetry()
        startAutomaticPass(.accountChange)
    }

    func accountDidChange() {
        epoch = UUID()
        let hadSession = session != nil
        account = .unknown
        profile = .unverified
        retryAttempt = 0
        if hadSession { for observer in observers.values { observer.yield(nil) } }
        recentChanged()
    }

    private func signedOut() {
        accountDidChange()
        profile = .unavailable
        account = .signedOut
        maintainRecent(account: nil)
        guard var record = verifiedAccount, record.signedOut != true else { return }
        record.signedOut = true
        verifiedAccount = record
        _ = try? capacity.writeBeyondLimit(record, to: files.root.appending(path: Self.verifiedAccountFile))
    }

    private func rememberVerifiedAccount(_ account: String) throws {
        guard lastVerified != account else { return }
        let since: Date?
        if let previous = verifiedAccount, previous.accountIdentifier != account { since = .now } else { since = verifiedAccount?.since }
        let record = VerifiedAccount(accountIdentifier: account, since: since, signedOut: nil)
        try capacity.writeBeyondLimit(record, to: files.root.appending(path: Self.verifiedAccountFile))
        verifiedAccount = record
    }

    private var owner: String? { session?.accountIdentifier ?? lastVerified }

    @discardableResult public func refresh() async throws -> DictationProfileSnapshot? {
        do {
            let snapshot = try await resolve()
            if !profileFetched { scheduleRetryUnlessPending() }
            return snapshot
        } catch {
            if !(error is CancellationError) { scheduleRetryUnlessPending() }
            throw error
        }
    }

    private func scheduleRetryUnlessPending() {
        if retry == nil, !publishing { _ = scheduleRetry() }
    }

    private func resolveAccount() async throws {
        do { _ = try await resolve() }
        catch DictationLibraryError.accountChanged { _ = try await resolve() }
    }

    private func resolve() async throws -> DictationProfileSnapshot? {
        observeAccount()
        let generation = epoch
        let attempt = confirmation
        do {
            let identity: String?
            do { identity = try await cloud.accountIdentifier() } catch { throw cloudError(error) }
            guard let identifier = identity else {
                guard generation == epoch else { throw DictationLibraryError.accountChanged }
                signedOut()
                throw DictationLibraryError.accountUnavailable
            }
            guard generation == epoch else { throw DictationLibraryError.accountChanged }
            if let session, session.accountIdentifier != identifier {
                accountDidChange()
                throw DictationLibraryError.accountChanged
            }
            if session == nil {
                account = .unconfirmed(DictationAccountSession(accountIdentifier: identifier, epoch: epoch))
                for observer in observers.values { observer.yield(session) }
            }
            if attempt == confirmation, case .unconfirmed(let session) = account { account = .confirmed(session, profileFetched: false) }
            let cachedURL = files.partition(identifier).appending(path: "profile.json")
            if FileManager.default.fileExists(atPath: cachedURL.path) {
                let cached = try LibraryFiles.read(DictationProfileSnapshot.self, at: cachedURL)
                guard cached.accountIdentifier == identifier else { throw DictationLibraryError.accountChanged }
                profile = .ready(cached)
                profileObserved(cached, fetched: false)
            }
            if recentMaintainedEpoch != generation {
                recentMaintainedEpoch = generation
                maintainRecent(account: identifier)
            }
            recentChanged()
            startEarlyResults()
            try await measuredCapacity()
            guard generation == epoch, session?.accountIdentifier == identifier else { throw DictationLibraryError.accountChanged }
            try rememberVerifiedAccount(identifier)
            let value: DictationProfile?
            let revision = profileRevision
            do { value = try await cloud.profile() }
            catch {
                guard generation == epoch, session?.accountIdentifier == identifier else { throw DictationLibraryError.accountChanged }
                noteProfile(fetched: false)
                let failure = cloudError(error)
                if case .ready(let cached) = profile, cached.accountIdentifier == identifier { return cached }
                throw failure
            }
            let confirmedIdentity: String?
            do { confirmedIdentity = try await cloud.accountIdentifier() } catch { throw cloudError(error) }
            guard generation == epoch else { throw DictationLibraryError.accountChanged }
            guard confirmedIdentity == identifier else {
                if confirmedIdentity == nil { signedOut(); throw DictationLibraryError.accountUnavailable }
                accountDidChange()
                throw DictationLibraryError.accountChanged
            }
            noteProfile(fetched: attempt == confirmation)
            if revision != profileRevision {
                if case .ready(let snapshot) = profile { return snapshot }
                if case .absent = profile { return nil }
                throw DictationLibraryError.profileUnavailable
            }
            guard let value else { profile = .absent; return nil }
            return try hold(value, account: identifier)
        } catch {
            if generation == epoch, case .ready = profile {} else if generation == epoch { profile = .unavailable }
            throw Self.libraryError(error)
        }
    }

    private func noteProfile(fetched: Bool) {
        if case .confirmed(let session, _) = account { account = .confirmed(session, profileFetched: fetched) }
    }

    private func hold(_ value: DictationProfile, account: String) throws -> DictationProfileSnapshot {
        let snapshot = DictationProfileSnapshot(accountIdentifier: account, refreshedAt: .now, profile: value)
        try capacity.writeBeyondLimit(snapshot, to: files.partition(account).appending(path: "profile.json"))
        profile = .ready(snapshot)
        profileObserved(snapshot, fetched: true)
        return snapshot
    }

    private static func libraryError(_ error: any Error) -> any Error {
        if error is DictationLibraryError || error is CancellationError { return error }
        if Task.isCancelled, let error = error as? CKError, error.code == .operationCancelled { return CancellationError() }
        return DictationLibraryError(error)
    }

    private func cloudError(_ error: any Error) -> any Error {
        if let cloud = error as? CKError, let seconds = cloud.retryAfterSeconds, seconds.isFinite, seconds > 0 {
            retryAfter = max(retryAfter ?? .zero, .seconds(seconds))
        }
        return Self.libraryError(error)
    }

    public func saveProfile(_ value: DictationProfile, session lease: DictationAccountSession) async throws {
        try validateAccountSession(lease)
        let current = try await verifiedSession()
        guard current == lease else { throw DictationLibraryError.accountChanged }
        try await cloud.saveProfile(value)
        try validateAccountSession(lease)
        profileRevision = UUID()
        _ = try hold(value, account: lease.accountIdentifier)
        _ = try? await refresh()
        try validateAccountSession(lease)
    }

    public func updateDictionarySnapshot(_ terms: [String], session lease: DictationAccountSession) throws {
        try validateAccountSession(lease)
        guard case .ready(let snapshot) = profile else { throw DictationLibraryError.profileUnavailable }
        var value = snapshot.profile
        value.dictionary = terms
        let updated = DictationProfileSnapshot(accountIdentifier: lease.accountIdentifier, refreshedAt: snapshot.refreshedAt, profile: value)
        try capacity.writeBeyondLimit(updated, to: files.partition(lease.accountIdentifier).appending(path: "profile.json"))
        profile = .ready(updated)
    }

    public func restoreCachedProfile(session lease: DictationAccountSession) async throws -> Bool {
        try validateAccountSession(lease)
        let url = files.partition(lease.accountIdentifier).appending(path: "profile.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let snapshot = try LibraryFiles.read(DictationProfileSnapshot.self, at: url)
        guard snapshot.accountIdentifier == lease.accountIdentifier else { throw DictationLibraryError.accountChanged }
        try await saveProfile(snapshot.profile, session: lease)
        return true
    }

    public func makePlan(context: DictationContext, capabilities: DictationCapabilities) throws -> DictationPlan {
        let (profile, owner) = try planningProfile()
        return DictationPlan(profile: profile, context: context, capabilities: capabilities, owner: owner)
    }

    public func makePlan(context: DictationContext, capabilities: DictationCapabilities, dictionary: [String]) throws -> DictationPlan {
        var (profile, owner) = try planningProfile()
        profile.dictionary = dictionary
        return DictationPlan(profile: profile, context: context, capabilities: capabilities, owner: owner)
    }

    private func planningProfile() throws -> (DictationProfile, DictationPlan.Owner) {
        switch profile {
        case .ready(let snapshot):
            guard let session else { return (snapshot.profile, .expected(snapshot.accountIdentifier)) }
            guard snapshot.accountIdentifier == session.accountIdentifier else { throw DictationLibraryError.profileUnavailable }
            return (snapshot.profile, confirmed ? .session(session) : .expected(session.accountIdentifier))
        case .absent:
            throw session == nil ? DictationLibraryError.accountUnavailable : DictationLibraryError.notConfigured
        case .unverified, .unavailable:
            throw session == nil ? DictationLibraryError.accountUnavailable : DictationLibraryError.profileUnavailable
        }
    }

    public nonisolated func validateAccountSession(_ lease: DictationAccountSession) throws {
        try Task.checkCancellation()
        guard accountSession() == lease else { throw DictationLibraryError.accountChanged }
    }

    public func beginCapture(plan: DictationPlan) throws -> DictationCaptureWriter {
        guard plan.archiveEnabled else { throw DictationLibraryError.archiveDisabled }
        let (stamp, expected) = try captureOwner(for: plan)
        try capacity.requireHeadroom(Self.captureHeadroomBytes)
        let capture = DictationCapture(formatVersion: 1, id: UUID(), account: stamp, source: source, startedAt: .now, sampleRate: nil, plan: plan, finishedAt: nil, interrupted: false, originalSHA256: nil, originalByteCount: nil, expectedAccount: expected)
        let writer = try DictationCaptureWriter(capture: capture, folder: files.folder(capture.id, account: capture.account?.accountIdentifier), capacity: capacity, ownership: ownership) { [weak self] id in
            Task { await self?.captureSealed(id) }
        }
        writers[capture.id] = WeakWriter(value: writer)
        staleCaptures.insert(capture.id)
        if publishing { publishAgain = true }
        newWorkArrived()
        return writer
    }

    private func captureOwner(for plan: DictationPlan) throws -> (DictationAccountStamp?, String?) {
        switch plan.owner {
        case .session(let lease):
            try validateAccountSession(lease)
            return confirmed ? (Self.stamp(lease), nil) : (nil, lease.accountIdentifier)
        case .expected(let account):
            guard let session, confirmed, session.accountIdentifier == account else { return (nil, account) }
            return (Self.stamp(session), nil)
        case .unverified:
            return (nil, nil)
        }
    }

    private static func stamp(_ lease: DictationAccountSession) -> DictationAccountStamp {
        DictationAccountStamp(accountIdentifier: lease.accountIdentifier, epoch: lease.epoch)
    }

    public func addResult(_ result: DictationResultVersion) async throws {
        try await measuredCapacity()
        let folder = try captureFolder(result.captureID)
        let destination = folder.appending(path: "results/\(result.id.uuidString).json")
        if FileManager.default.fileExists(atPath: destination.path) {
            guard try LibraryFiles.read(DictationResultVersion.self, at: destination) == result else { throw DictationLibraryError.contentConflict(result.id.uuidString) }
            return
        }
        try capacity.writeBeyondLimit(result, to: destination)
        staleCaptures.insert(result.captureID)
        if publishing { publishAgain = true }
        newWorkArrived()
        if result.sharesEarly {
            if resultWindow > .zero, let writer = writers[result.captureID]?.value, !writer.isFinished {
                unsealedResults[result.id] = result.captureID
                Task { [weak self] in
                    try? await Task.sleep(for: Self.sealWindow)
                    await self?.sendUnsealed { $0 == result.captureID }
                }
            } else {
                earlyResults[result.id] = result.captureID
                startEarlyResults()
            }
            requestRecent(result.captureID)
        }
    }

    private func sendUnsealed(_ matches: (UUID) -> Bool) {
        let ready = unsealedResults.filter { matches($0.value) }
        for (result, capture) in ready {
            unsealedResults[result] = nil
            earlyResults[result] = capture
        }
        startEarlyResults()
    }

    private func captureSealed(_ id: UUID) {
        staleCaptures.insert(id)
        journal.update([id]) { $0.savedAt = .now }
        sendUnsealed { $0 == id }
        requestRecent(id)
    }

    public func deliveries() -> [DictationDelivery] { journal.deliveries }

    public func capture(id: UUID) throws -> DictationCapture? {
        guard let folder = try findCaptureFolder(id) else { return nil }
        let capture = try LibraryFiles.read(DictationCapture.self, at: folder.appending(path: "capture.json"))
        guard let account = capture.account?.accountIdentifier else {
            guard awaits(expected: capture.expectedAccount, startedAt: capture.startedAt, owner: owner) else { throw DictationLibraryError.accountUnavailable }
            return capture
        }
        guard let session else { throw DictationLibraryError.accountUnavailable }
        guard account == session.accountIdentifier else { throw DictationLibraryError.accountChanged }
        return capture
    }

    public func validateCapture(id: UUID) throws {
        guard try capture(id: id) != nil else { throw DictationLibraryError.invalidCapture(id) }
    }

    public func ownership(ofCapture id: UUID) throws -> DictationCaptureOwnership {
        guard let folder = try findCaptureFolder(id) else { return .unknown }
        let capture = try LibraryFiles.read(DictationCapture.self, at: folder.appending(path: "capture.json"))
        if let account = capture.account?.accountIdentifier { return account == session?.accountIdentifier ? .current : .otherAccount }
        return awaits(expected: capture.expectedAccount, startedAt: capture.startedAt, owner: owner) ? .awaitingVerification : .held
    }

    private func awaits(expected: String?, startedAt: Date, owner: String?) -> Bool {
        guard let owner else { return false }
        if let expected { return expected == owner }
        guard let verifiedAccount else { return true }
        guard verifiedAccount.accountIdentifier == owner else { return false }
        return verifiedAccount.since.map { startedAt >= $0 } ?? true
    }

    private func assign(_ capture: DictationCapture, from folder: URL, to lease: DictationAccountSession) throws {
        var capture = capture
        staleCaptures.insert(capture.id)
        let destination = files.folder(capture.id, account: lease.accountIdentifier)
        if folder.resolvingSymlinksInPath().path != destination.resolvingSymlinksInPath().path {
            guard !FileManager.default.fileExists(atPath: destination.path) else { throw DictationLibraryError.contentConflict(capture.id.uuidString) }
            try RecordingFileSystem.createProtectedDirectory(destination.deletingLastPathComponent())
            try FileManager.default.moveItem(at: folder, to: destination)
            try RecordingFileSystem.syncDirectory(destination.deletingLastPathComponent())
        }
        capture.account = Self.stamp(lease)
        capture.expectedAccount = nil
        try capacity.writeBeyondLimit(capture, to: destination.appending(path: "capture.json"))
    }

    private func adoptCaptures(for lease: DictationAccountSession) async throws {
        try rememberVerifiedAccount(lease.accountIdentifier)
        let candidates = try await indexedCaptures().filter {
            $0.account == nil && $0.sealed && writers[$0.id]?.value?.isFinished != false
                && awaits(expected: $0.expectedAccount, startedAt: $0.startedAt, owner: lease.accountIdentifier)
        }
        for summary in candidates {
            try requireConfirmed(lease)
            do {
                let capture = try LibraryFiles.read(DictationCapture.self, at: summary.folder.appending(path: "capture.json"))
                guard capture.account == nil, awaits(expected: capture.expectedAccount, startedAt: capture.startedAt, owner: lease.accountIdentifier) else { continue }
                try assign(capture, from: summary.folder, to: lease)
                publishFailures[summary.folder.path] = nil
            } catch {
                publishFailures[summary.folder.path] = DictationLibraryError(error)
            }
        }
    }

    public func adopt(folder: URL) async throws -> DictationCapture {
        try await measuredCapacity()
        let capture = try LibraryFiles.read(DictationCapture.self, at: folder.appending(path: "capture.json"))
        guard capture.account == nil, folder.lastPathComponent == capture.id.uuidString else { throw DictationLibraryError.invalidCapture(capture.id) }
        if let existing = try findCaptureFolder(capture.id) {
            let held = try LibraryFiles.read(DictationCapture.self, at: existing.appending(path: "capture.json"))
            guard held.startedAt == capture.startedAt, held.source == capture.source else { throw DictationLibraryError.contentConflict(capture.id.uuidString) }
            try RecordingFileSystem.remove(folder)
            return held
        }
        let destination = files.folder(capture.id, account: nil)
        let bytes = try LibraryFiles(root: folder).usedBytes()
        try RecordingFileSystem.createProtectedDirectory(destination.deletingLastPathComponent())
        try FileManager.default.moveItem(at: folder, to: destination)
        try RecordingFileSystem.syncDirectory(destination.deletingLastPathComponent())
        capacity.grow(bytes)
        staleCaptures.insert(capture.id)
        journal.update([capture.id]) { $0.savedAt = capture.finishedAt ?? .now }
        if capture.originalSHA256 == nil { _ = try await recoverInterruptedCaptures() }
        if let session, confirmed { try await adoptCaptures(for: session) }
        if publishing { publishAgain = true }
        newWorkArrived()
        requestRecent(capture.id)
        return capture
    }

    public func recoverInterruptedCaptures() async throws -> [DictationCapture] {
        try await measuredCapacity()
        var recovered: [DictationCapture] = []
        let candidates = Set(try await indexedCaptures().filter { !$0.sealed || $0.hasJournal }.map(\.folder.path))
            .union(readFailures.keys).union(recoveryFailures.keys)
        for folder in candidates.map({ URL(fileURLWithPath: $0, isDirectory: true) }) {
            guard FileManager.default.fileExists(atPath: folder.path) else { recoveryFailures[folder.path] = nil; continue }
            if let id = UUID(uuidString: folder.lastPathComponent) { staleCaptures.insert(id) }
            do {
                let capture = try LibraryFiles.read(DictationCapture.self, at: folder.appending(path: "capture.json"))
                guard capture.id.uuidString == folder.lastPathComponent else { throw DictationLibraryError.invalidCapture(capture.id) }
                guard writers[capture.id]?.value?.isFinished != false else { continue }
                if let recovery = recoveries[capture.id] {
                    _ = await recovery.result
                    continue
                }
                if capture.originalSHA256 != nil {
                    let journal = folder.appending(path: "journal")
                    try capacity.remove(journal)
                    recoveryFailures[folder.path] = nil
                    continue
                }
                let pcm = folder.appending(path: "journal/\(capture.id.uuidString)/audio.pcm")
                let original = folder.appending(path: "original.caf")
                let originalExists = FileManager.default.fileExists(atPath: original.path)
                let hasAudio: Bool
                do { hasAudio = (try pcm.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) >= 2 }
                catch where RecordingFileSystem.isMissing(error) { hasAudio = false }
                guard originalExists || hasAudio else {
                    if try writers[capture.id] == nil || LibraryFiles.results(in: folder).isEmpty { try capacity.remove(folder) }
                    recoveryFailures[folder.path] = nil
                    continue
                }
                let recovery = Task {
                    let sealed = try await Self.sealInterrupted(capture, pcm: pcm, original: original, capacity: capacity)
                    try capacity.writeBeyondLimit(sealed, to: folder.appending(path: "capture.json"))
                    try capacity.remove(folder.appending(path: "journal"))
                    journal.update([sealed.id]) { $0.savedAt = .now }
                    requestRecent(sealed.id)
                    return sealed
                }
                recoveries[capture.id] = recovery
                defer {
                    recoveries[capture.id] = nil
                    staleCaptures.insert(capture.id)
                }
                recovered.append(try await recovery.value)
                recoveryFailures[folder.path] = nil
            } catch {
                recoveryFailures[folder.path] = DictationLibraryError(error)
            }
        }
        return recovered
    }

    @concurrent private static func sealInterrupted(_ capture: DictationCapture, pcm: URL, original: URL,
                                                    capacity: LibraryCapacity) async throws -> DictationCapture {
        var capture = capture
        if !FileManager.default.fileExists(atPath: original.path) {
            guard let rate = capture.sampleRate else { throw DictationLibraryError.invalidConfiguration }
            try capacity.remove(original.appendingPathExtension("sealing"))
            try OpusOriginal.seal(pcm: pcm, sampleRate: rate, destination: original, capacity: capacity)
        }
        capture.interrupted = true
        capture.finishedAt = .now
        capture.originalSHA256 = try LibraryFiles.hashFile(original)
        capture.originalByteCount = Int64(try original.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        return capture
    }

    public func entries() async throws -> [DictationArchiveEntry] {
        guard let lease = session else { return [] }
        let captures = try await listedCaptures(for: lease)
        let read = await Self.archiveEntries(captures)
        try validateAccountSession(lease)
        entryFailures = read.failures
        return read.entries
    }

    public func entry(for id: UUID) async throws -> DictationArchiveEntry? {
        guard let lease = session else { return nil }
        guard let summary = try await listedCaptures(for: lease).first(where: { $0.id == id }) else { return nil }
        let read = await Self.archiveEntries([summary])
        try validateAccountSession(lease)
        if let failure = read.failures.first { throw failure.value }
        return read.entries.first
    }

    public func unpublishedEntries() async throws -> [DictationArchiveEntry] {
        guard let lease = session else { return [] }
        let captures = try await indexedCaptures().filter { $0.isPending(for: lease.accountIdentifier) }
        try validateAccountSession(lease)
        let read = await Self.archiveEntries(captures)
        try validateAccountSession(lease)
        for summary in captures { entryFailures[summary.folder.path] = read.failures[summary.folder.path] }
        return read.entries
    }

    private func listedCaptures(for lease: DictationAccountSession) async throws -> [CaptureSummary] {
        let partition = files.partition(lease.accountIdentifier).lastPathComponent
        let captures = try await indexedCaptures().filter {
            $0.folder.deletingLastPathComponent().lastPathComponent == partition || ($0.account == nil && awaits(expected: $0.expectedAccount, startedAt: $0.startedAt, owner: lease.accountIdentifier))
        }
        try validateAccountSession(lease)
        return captures
    }

    @concurrent private static func archiveEntries(_ captures: [CaptureSummary]) async -> (entries: [DictationArchiveEntry], failures: [String: DictationLibraryError]) {
        var entries: [DictationArchiveEntry] = []
        var failures: [String: DictationLibraryError] = [:]
        for summary in captures {
            let original = summary.folder.appending(path: "original.caf")
            do {
                let capture = try LibraryFiles.read(DictationCapture.self, at: summary.folder.appending(path: "capture.json"))
                entries.append(DictationArchiveEntry(capture: capture, results: try LibraryFiles.results(in: summary.folder),
                    originalURL: FileManager.default.fileExists(atPath: original.path) ? original : nil, published: summary.published))
            } catch { failures[summary.folder.path] = DictationLibraryError(error) }
        }
        return (entries.sorted { $0.capture.startedAt > $1.capture.startedAt }, failures)
    }

    private struct PublicationCapture {
        let capture: DictationCapture
        let folder: URL
        let acknowledged: Set<String>
        let results: [URL]
    }

    private struct CaptureSummary: Sendable {
        let id: UUID
        let folder: URL
        let account: String?
        let expectedAccount: String?
        let startedAt: Date
        let finishedAt: Date?
        let originalByteCount: Int64?
        let interrupted: Bool
        let hasResults: Bool
        let sealed: Bool
        let published: Bool
        let hasOriginal: Bool
        let hasJournal: Bool

        func isPending(for account: String?) -> Bool {
            self.account != nil && self.account == account && sealed && !published
        }
    }

    private struct LoadedIndex: Sendable {
        let summaries: [String: CaptureSummary]
        let failures: [String: DictationLibraryError]
    }

    private func indexedCaptures() async throws -> [CaptureSummary] {
        if index == nil {
            let load = indexLoad ?? Task { [files, chunkBytes] in try await Self.loadIndex(files: files, chunkBytes: chunkBytes) }
            indexLoad = load
            let loaded: LoadedIndex
            do { loaded = try await load.value } catch {
                if indexLoad == load { indexLoad = nil }
                throw error
            }
            if indexLoad == load { indexLoad = nil }
            if index == nil {
                index = loaded.summaries
                readFailures = loaded.failures
            }
        }
        try refreshStaleEntries()
        guard let index else { preconditionFailure("The capture index is loaded before it is read") }
        return Array(index.values)
    }

    private func refreshStaleEntries() throws {
        guard let current = index else { return }
        var folders = Set(readFailures.keys)
        for (path, summary) in current where !summary.sealed { folders.insert(path) }
        if !staleCaptures.isEmpty {
            for partition in try Self.partitions(in: files) {
                for id in staleCaptures { folders.insert(partition.appending(path: id.uuidString, directoryHint: .isDirectory).path) }
            }
            staleCaptures.removeAll()
        }
        for path in folders { reread(path) }
    }

    private func reread(_ path: String) {
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        guard FileManager.default.fileExists(atPath: path) else {
            index?[path] = nil
            readFailures[path] = nil
            return
        }
        do {
            index?[path] = try Self.summary(of: folder, files: files, chunkBytes: chunkBytes)
            readFailures[path] = nil
        } catch {
            index?[path] = nil
            readFailures[path] = DictationLibraryError(error)
        }
    }

    @concurrent private static func loadIndex(files: LibraryFiles, chunkBytes: Int) async throws -> LoadedIndex {
        var summaries: [String: CaptureSummary] = [:]
        var failures: [String: DictationLibraryError] = [:]
        for partition in try partitions(in: files) {
            for folder in try captureFolders(in: partition) {
                do { summaries[folder.path] = try summary(of: folder, files: files, chunkBytes: chunkBytes) }
                catch { failures[folder.path] = DictationLibraryError(error) }
            }
        }
        return LoadedIndex(summaries: summaries, failures: failures)
    }

    private static func partitions(in files: LibraryFiles) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: files.root.path).compactMap { name in
            let partition = files.root.appending(path: name, directoryHint: .isDirectory)
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: partition.path, isDirectory: &isDirectory) && isDirectory.boolValue ? partition : nil
        }
    }

    private static func captureFolders(in partition: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(atPath: partition.path).compactMap { name in
            UUID(uuidString: name) == nil ? nil : partition.appending(path: name, directoryHint: .isDirectory)
        }
    }

    private static func summary(of folder: URL, files: LibraryFiles, chunkBytes: Int) throws -> CaptureSummary {
        let item = try publication(at: folder, files: files)
        let capture = item.capture
        return CaptureSummary(id: capture.id, folder: folder, account: capture.account?.accountIdentifier, expectedAccount: capture.expectedAccount,
            startedAt: capture.startedAt, finishedAt: capture.finishedAt, originalByteCount: capture.originalByteCount,
            interrupted: capture.interrupted, hasResults: !item.results.isEmpty, sealed: capture.originalSHA256 != nil, published: isPublished(item, chunkBytes: chunkBytes),
            hasOriginal: FileManager.default.fileExists(atPath: folder.appending(path: "original.caf").path),
            hasJournal: FileManager.default.fileExists(atPath: folder.appending(path: "journal").path))
    }

    private static func publication(at folder: URL, files: LibraryFiles) throws -> PublicationCapture {
        let capture = try LibraryFiles.read(DictationCapture.self, at: folder.appending(path: "capture.json"))
        if let account = capture.account?.accountIdentifier,
           folder.standardizedFileURL != files.folder(capture.id, account: account).standardizedFileURL {
            throw DictationLibraryError.invalidCapture(capture.id)
        }
        return try PublicationCapture(capture: capture, folder: folder, acknowledged: acknowledgements(folder), results: LibraryFiles.resultFiles(in: folder))
    }

    private static func chunkNames(_ id: UUID, byteCount: Int64?, chunkBytes: Int) -> [String] {
        guard let count = byteCount, count > 0 else { return [] }
        return (0..<Int((count - 1) / Int64(chunkBytes) + 1)).map { DictationLibrarySchema.chunkName(id, index: $0) }
    }

    private static func isPublished(_ item: PublicationCapture, chunkBytes: Int) -> Bool {
        guard item.capture.originalSHA256 != nil, let count = item.capture.originalByteCount, count > 0 else { return false }
        let expected = [DictationLibrarySchema.captureName(item.capture.id)] + chunkNames(item.capture.id, byteCount: count, chunkBytes: chunkBytes)
            + item.results.map { DictationLibrarySchema.resultName(UUID(uuidString: $0.deletingPathExtension().lastPathComponent)!) }
        return Set(expected).isSubset(of: item.acknowledged)
    }

    public func status() async throws -> DictationPublicationStatus {
        let captures = try await indexedCaptures()
        let current = session?.accountIdentifier
        let owner = owner
        var pending = 0
        var held = 0
        var unverified = 0
        for capture in captures {
            if capture.account == nil {
                if awaits(expected: capture.expectedAccount, startedAt: capture.startedAt, owner: owner) { if capture.sealed { pending += 1 } }
                else { held += 1; unverified += 1 }
            }
            else if capture.account != current { held += 1 }
            else if capture.isPending(for: current) { pending += 1 }
        }
        let partitions = [files.partition(current).path, files.partition(nil).path]
        var messages: [UUID: DictationLibraryError] = [:]
        for source in [readFailures, entryFailures, recoveryFailures, publishFailures, reclaimFailures] {
            for (path, message) in source {
                let folder = URL(fileURLWithPath: path, isDirectory: true)
                guard partitions.contains(folder.deletingLastPathComponent().path), let id = UUID(uuidString: folder.lastPathComponent) else { continue }
                messages[id] = message
            }
        }
        let failures = messages.map { DictationCaptureFailure(captureID: $0.key, error: $0.value) }.sorted { $0.captureID.uuidString < $1.captureID.uuidString }
        return DictationPublicationStatus(pendingCaptureCount: pending, heldCaptureCount: held, unverifiedCaptureCount: unverified, usedBytes: capacity.usedBytes, capacityBytes: capacity.limit, failures: failures, recentSharingFailure: recentFailure)
    }

    private func capturesInPartition(of lease: DictationAccountSession) async throws -> [CaptureSummary] {
        try validateAccountSession(lease)
        let partition = files.partition(lease.accountIdentifier).lastPathComponent
        let captures = try await indexedCaptures().filter { $0.folder.deletingLastPathComponent().lastPathComponent == partition }
        try validateAccountSession(lease)
        return captures
    }

    private func releasableOriginal(_ summary: CaptureSummary, account: String) -> URL? {
        staleCaptures.insert(summary.id)
        guard let item = try? Self.publication(at: summary.folder, files: files), item.capture.account?.accountIdentifier == account,
              Self.isPublished(item, chunkBytes: chunkBytes) else { return nil }
        let original = summary.folder.appending(path: "original.caf")
        return FileManager.default.fileExists(atPath: original.path) ? original : nil
    }

    private func release(_ original: URL) throws -> Int64 {
        try capacity.writeBeyondLimit(ReleaseMarker(releasedAt: .now), to: original.deletingLastPathComponent().appending(path: Self.releaseMarker))
        let size = Int64(try original.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        try RecordingFileSystem.remove(original)
        capacity.release(size)
        return size
    }

    private func reclaimPublishedOriginals(lease: DictationAccountSession) async throws {
        var failures: [String: DictationLibraryError] = [:]
        defer { reclaimFailures = failures }
        let retainedBytes = capacity.limit / 2
        guard capacity.usedBytes > retainedBytes else { return }
        let receipts = receiptGeneration
        var remaining = try await indexedCaptures()
            .filter { $0.account == lease.accountIdentifier && $0.published && $0.hasOriginal }
            .sorted { $0.startedAt < $1.startedAt }[...]
        while capacity.usedBytes > retainedBytes, !remaining.isEmpty, !publishAgain {
            var batch: [(item: CaptureSummary, names: [String])] = []
            var batchBytes: Int64 = 0
            while batchBytes < capacity.usedBytes - retainedBytes, let item = remaining.popFirst() {
                batch.append((item, [DictationLibrarySchema.captureName(item.id)] + Self.chunkNames(item.id, byteCount: item.originalByteCount, chunkBytes: chunkBytes)))
                batchBytes += item.originalByteCount ?? 0
            }
            let missing: Set<CKRecord.ID>
            do { missing = try await cloud.missing(batch.flatMap(\.names).map { CKRecord.ID(recordName: $0, zoneID: DictationLibrarySchema.zone) }) }
            catch is CancellationError { throw CancellationError() }
            catch {
                let failure = cloudError(error)
                try requireConfirmed(lease)
                if DictationLibraryError(error).stopsPublication { throw failure }
                if let oldest = batch.first?.item {
                    failures[oldest.folder.path] = DictationLibraryError(error)
                }
                return
            }
            try requireConfirmed(lease)
            guard receipts == receiptGeneration, !publishAgain else { return }
            let missingNames = Set(missing.map(\.recordName))
            for (item, names) in batch {
                let folder = item.folder.path
                guard !names.contains(where: missingNames.contains) else {
                    failures[folder] = .cloudOriginalMissing
                    continue
                }
                guard capacity.usedBytes > retainedBytes, let original = releasableOriginal(item, account: lease.accountIdentifier) else { continue }
                do { _ = try release(original) } catch { failures[folder] = DictationLibraryError(error) }
            }
        }
    }

    @discardableResult public func reseedPublication(session: DictationAccountSession) async throws -> Int {
        let captures = try await capturesInPartition(of: session)
        receiptGeneration += 1
        if publishing { publishAgain = true }
        var reset = 0
        for capture in captures {
            let receipts = capture.folder.appending(path: Self.acknowledgementFile)
            guard FileManager.default.fileExists(atPath: receipts.path) else { continue }
            staleCaptures.insert(capture.id)
            try capacity.remove(receipts)
            reset += 1
        }
        return reset
    }

    @discardableResult public func publishPending() async throws -> DictationPublicationStatus {
        try await pass(.request, resolvingAccount: false)
    }

    public func publicationOutcomes() -> AsyncStream<DictationPublicationOutcome> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
            outcomeObservers[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeOutcomeObserver(id) } }
        }
    }

    private func removeOutcomeObserver(_ id: UUID) { outcomeObservers.removeValue(forKey: id) }

    private func pass(_ trigger: DictationPublicationOutcome.Trigger, resolvingAccount: Bool) async throws -> DictationPublicationStatus {
        guard !publishing else { publishAgain = true; return try await status() }
        publishing = true
        defer { publishing = false }
        let start = ContinuousClock.now
        do {
            if resolvingAccount, session == nil || !confirmed || !profileFetched { try await resolveAccount() }
            var status: DictationPublicationStatus
            repeat { status = try await publishPasses() } while publishAgain
            settle(trigger, since: start, .success(status))
            return status
        } catch {
            let failure = Self.libraryError(error)
            settle(trigger, since: start, .failure(failure))
            throw failure
        }
    }

    private func settle(_ trigger: DictationPublicationOutcome.Trigger, since start: ContinuousClock.Instant, _ result: Result<DictationPublicationStatus, any Error>) {
        var nextAttempt: Duration?
        var failure: DictationLibraryError?
        switch result {
        case .success(let status):
            if !profileFetched || status.failures.contains(where: { if case .cloudFailure = $0.error { true } else { false } }) {
                nextAttempt = scheduleRetry()
            } else {
                retryAttempt = 0
                cancelRetry()
            }
        case .failure(let error):
            if error is CancellationError { _ = scheduleRetry(); return }
            failure = DictationLibraryError(error)
            journal.update((index ?? [:]).values.filter { $0.isPending(for: session?.accountIdentifier) }.map(\.id)) { $0.failed(error, at: .now) }
            nextAttempt = scheduleRetry()
        }
        let outcome = DictationPublicationOutcome(trigger: trigger, duration: start.duration(to: .now), status: try? result.get(), error: failure, nextAttempt: nextAttempt)
        for observer in outcomeObservers.values { observer.yield(outcome) }
    }

    private func scheduleRetry() -> Duration? {
        guard let schedule else { return nil }
        if case .signedOut = account { return nil }
        let delay = retryAfter ?? schedule.delay(attempt: retryAttempt)
        let requestedByServer = retryAfter != nil
        retryAfter = nil
        retryAttempt += 1
        cancelRetry()
        let id = UUID()
        retry = Retry(id: id, requestedByServer: requestedByServer, task: Task { [weak self] in
            do { try await schedule.sleep(delay) } catch { return }
            await self?.retryFired(id)
        })
        return delay
    }

    private func cancelRetry() {
        retry?.task.cancel()
        retry = nil
    }

    private func retryFired(_ id: UUID) async {
        guard retry?.id == id else { return }
        retry = nil
        await automaticPass(.retry)
    }

    private func newWorkArrived() {
        retryAttempt = 0
        if let retry, !retry.requestedByServer { _ = scheduleRetry() }
    }

    func networkPathChanged(satisfied: Bool) {
        let restored = satisfied && !networkSatisfied
        networkSatisfied = satisfied
        guard restored, let retry, !retry.requestedByServer else { return }
        cancelRetry()
        startAutomaticPass(.networkRestored)
    }

    private func startAutomaticPass(_ trigger: DictationPublicationOutcome.Trigger) {
        Task { [weak self] in await self?.automaticPass(trigger) }
    }

    private func automaticPass(_ trigger: DictationPublicationOutcome.Trigger) async {
        _ = try? await pass(trigger, resolvingAccount: true)
    }

    private func publishPasses() async throws -> DictationPublicationStatus {
        do {
            repeat {
                publishAgain = false
                _ = try await recoverInterruptedCaptures()
                let lease = try await verifiedSession()
                try await adoptCaptures(for: lease)
                requestRecent(nil)
                try await publishEarlyResults(lease: lease)
                let pending = try await indexedCaptures()
                    .filter { $0.isPending(for: lease.accountIdentifier) }
                let awaited = pending.filter { resultDeadline($0).map { $0 > .now } ?? false }
                for summary in inSendingOrder(pending) where !awaited.contains(where: { $0.id == summary.id }) {
                    try requireConfirmed(lease)
                    defer { staleCaptures.insert(summary.id) }
                    do {
                        let item = try Self.publication(at: summary.folder, files: files)
                        guard item.capture.account?.accountIdentifier == lease.accountIdentifier, item.capture.originalSHA256 != nil else { continue }
                        try await upload(item, lease: lease)
                        publishFailures[summary.folder.path] = nil
                    } catch is ReceiptsReset { break }
                    catch is AudioTooSlow { publishAgain = true }
                    catch { try captureFailed(summary, error) }
                }
                try requireConfirmed(lease)
                try await reclaimPublishedOriginals(lease: lease)
                if !publishAgain, let deadline = awaited.compactMap(resultDeadline).min() { try await waitForResult(until: deadline) }
            } while publishAgain
            await recentTask?.value
            return try await status()
        } catch { throw Self.libraryError(error) }
    }

    private func inSendingOrder(_ captures: [CaptureSummary]) -> [CaptureSummary] {
        captures.sorted {
            let late = (postponed.contains($0.id), postponed.contains($1.id))
            return late.0 == late.1 ? $0.startedAt > $1.startedAt : late.1
        }
    }

    private func captureFailed(_ summary: CaptureSummary, _ error: any Error) throws {
        if case DictationLibraryError.accountChanged = error { throw error }
        if error is CancellationError { throw error }
        let failure = DictationLibraryError(error)
        if failure.stopsPublication {
            postponed.insert(summary.id)
            throw Self.libraryError(error)
        }
        publishFailures[summary.folder.path] = failure
    }

    private func resultDeadline(_ summary: CaptureSummary) -> Date? {
        guard resultWindow > .zero, !summary.hasResults, !summary.interrupted, let finishedAt = summary.finishedAt,
              finishedAt.timeIntervalSinceNow < 1, Self.sendsAsOne(summary.originalByteCount) else { return nil }
        return finishedAt.addingTimeInterval(resultWindow / .seconds(1))
    }

    private func waitForResult(until deadline: Date) async throws {
        let wait = Task { _ = try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow))) }
        resultWait = wait
        await withTaskCancellationHandler { await wait.value } onCancel: { wait.cancel() }
        resultWait = nil
        try Task.checkCancellation()
        publishAgain = true
    }

    private static func sendsAsOne(_ byteCount: Int64?) -> Bool {
        byteCount.map { $0 <= DictationLibrarySchema.bundledOriginalBytes } ?? false
    }

    @discardableResult private func upload(_ item: PublicationCapture, lease: DictationAccountSession) async throws -> Bool {
        let id = item.capture.id
        let upload = uploads[id] ?? Upload(results: Set(item.results.map(\.lastPathComponent)), task: Task {
            defer { uploads[id] = nil }
            do {
                let sent = try await publishCapture(item, lease: lease)
                postponed.remove(id)
                return sent
            } catch let slow as AudioTooSlow {
                throw slow
            } catch {
                journal.update([id]) { $0.failed(error, at: .now) }
                throw error
            }
        })
        uploads[id] = upload
        let sent = try await withTaskCancellationHandler { try await upload.task.value } onCancel: { upload.task.cancel() }
        if !upload.results.isSuperset(of: item.results.map(\.lastPathComponent)), publishing { publishAgain = true }
        return sent
    }

    private func publishCapture(_ item: PublicationCapture, lease: DictationAccountSession) async throws -> Bool {
        let receipts = receiptGeneration
        let capture = item.capture
        guard let byteCount = capture.originalByteCount, byteCount > 0 else { throw DictationLibraryError.invalidCapture(capture.id) }
        let folder = item.folder
        let missingChunks = Self.chunkNames(capture.id, byteCount: byteCount, chunkBytes: chunkBytes).enumerated().filter { !item.acknowledged.contains($0.element) }
        let captureName = DictationLibrarySchema.captureName(capture.id)
        let original = folder.appending(path: "original.caf")
        let released = FileManager.default.fileExists(atPath: folder.appending(path: Self.releaseMarker).path) && !FileManager.default.fileExists(atPath: original.path)
        if !released, !missingChunks.isEmpty || !item.acknowledged.contains(captureName) {
            guard try await Self.originalMatches(original, byteCount: byteCount, sha256: capture.originalSHA256) else { throw DictationLibraryError.contentConflict(capture.id.uuidString) }
        }
        var records: [CKRecord] = []
        var staged: [URL] = []
        defer { for file in staged { try? FileManager.default.removeItem(at: file) } }
        if !released {
            for (index, name) in missingChunks {
                if !records.isEmpty {
                    try await publish(records, lease: lease, folder: folder)
                    records = []
                }
                let staging = folder.appending(path: "upload-\(index).part")
                staged.append(staging)
                let expected = Int(min(Int64(chunkBytes), byteCount - Int64(index) * Int64(chunkBytes)))
                guard let hash = try await Self.stageChunk(of: original, offset: UInt64(index) * UInt64(chunkBytes), byteCount: expected, to: staging) else {
                    throw DictationLibraryError.contentConflict(capture.id.uuidString)
                }
                guard receipts == receiptGeneration else { throw ReceiptsReset() }
                let record = DictationLibrarySchema.record(type: DictationLibrarySchema.chunkRecordType, name: name, payload: Data(), hash: hash)
                record[DictationLibrarySchema.originalAssetKey] = CKAsset(fileURL: staging)
                records.append(record)
            }
        }
        guard receipts == receiptGeneration else { throw ReceiptsReset() }
        if !item.acknowledged.contains(captureName) {
            let payload = try LibraryFiles.encode(capture.publishedForm)
            records.append(DictationLibrarySchema.record(type: DictationLibrarySchema.captureRecordType, name: captureName, payload: payload, hash: LibraryFiles.hash(payload)))
        }
        var parents: [CKRecord] = []
        var selectedInFlight = false
        var carriesText = false
        var unreadable: (any Error)?
        for url in item.results {
            let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent)!
            let name = DictationLibrarySchema.resultName(id)
            guard !item.acknowledged.contains(name) else { continue }
            do {
                let data = try Data(contentsOf: url)
                let result = try LibraryFiles.decode(DictationResultVersion.self, from: data)
                guard result.id == id, result.captureID == capture.id else { throw DictationLibraryError.invalidRecord(name) }
                let record = DictationLibrarySchema.record(type: DictationLibrarySchema.resultRecordType, name: name, payload: data, hash: LibraryFiles.hash(data))
                if result.delivery == .unfiltered { parents.append(record) }
                else if inFlightRecords.contains(name) { selectedInFlight = true }
                else {
                    records.append(record)
                    carriesText = carriesText || result.sharesEarly
                }
            } catch { unreadable = unreadable ?? error }
        }
        if !selectedInFlight, unreadable == nil { records += parents }
        let sent = try await publish(records, within: carriesText ? textWindow : nil, lease: lease, folder: folder)
        if let unreadable { throw unreadable }
        return sent
    }

    @discardableResult private func publish(_ records: [CKRecord], within window: Duration? = nil, lease: DictationAccountSession, folder: URL) async throws -> Bool {
        let sent = try Self.acknowledgements(folder)
        let records = records.filter { !inFlightRecords.contains($0.recordID.recordName) && !sent.contains($0.recordID.recordName) }
        guard !records.isEmpty else { return false }
        try requireConfirmed(lease)
        let receipts = receiptGeneration
        let names = records.map(\.recordID.recordName)
        let captureID = UUID(uuidString: folder.lastPathComponent)!
        journal.update([captureID]) { $0.attemptedAt = .now }
        let hasAudio = records.contains { $0.recordType == DictationLibrarySchema.chunkRecordType }
        let start = ContinuousClock.now
        inFlightRecords.formUnion(names)
        do {
            defer { inFlightRecords.subtract(names) }
            if hasAudio, let window {
                try await BoundedCloud.bounded(window, expired: AudioTooSlow()) { [cloud] in try await cloud.create(records) }
            } else {
                try await cloud.create(records)
            }
            if hasAudio { audioIsSlow = start.duration(to: .now) > textWindow }
        } catch let slow as AudioTooSlow {
            audioIsSlow = true
            throw slow
        } catch {
            if hasAudio { audioIsSlow = true }
            let failure = cloudError(error)
            guard records.count > 1, !(failure is CancellationError), !DictationLibraryError(failure).stopsPublication else { throw failure }
            for record in records { try await publish([record], lease: lease, folder: folder) }
            return true
        }
        guard accountSession() == lease, confirmed else { throw DictationLibraryError.accountChanged }
        guard receipts == receiptGeneration else { throw ReceiptsReset() }
        try capacity.writeBeyondLimit(Self.acknowledgements(folder).union(names).sorted(), to: folder.appending(path: Self.acknowledgementFile))
        journal.update([captureID]) { delivery in
            if records.contains(where: { $0.recordType == DictationLibrarySchema.resultRecordType }) { delivery.textSentAt = delivery.textSentAt ?? .now }
            if records.contains(where: { $0.recordType == DictationLibrarySchema.captureRecordType }) { delivery.sentAt = .now }
        }
        return true
    }

    private func startEarlyResults() {
        guard earlyTask == nil, !earlyResults.isEmpty, session != nil, confirmed else { return }
        earlyTask = Task { [weak self] in await self?.drainEarlyResults() }
    }

    private func drainEarlyResults() async {
        while let lease = session, confirmed, let next = earlyResults.first {
            earlyResults[next.key] = nil
            do {
                if try await publishEarlyResult(next.key, captureID: next.value, lease: lease), publishing { publishAgain = true }
            } catch is CancellationError {
                break
            } catch {
                guard case .cloudFailure = DictationLibraryError(error) else { continue }
                if publishing { publishAgain = true } else { scheduleRetryUnlessPending() }
            }
        }
        earlyTask = nil
    }

    private func publishEarlyResults(lease: DictationAccountSession) async throws {
        let candidates = try await indexedCaptures()
            .filter { $0.account == lease.accountIdentifier && !$0.published && $0.hasResults }
        for summary in inSendingOrder(candidates) {
            try requireConfirmed(lease)
            do {
                for url in try LibraryFiles.resultFiles(in: summary.folder) {
                    guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent), unsealedResults[id] == nil else { continue }
                    try await publishEarlyResult(id, captureID: summary.id, lease: lease)
                }
            } catch is ReceiptsReset { return }
            catch { try captureFailed(summary, error) }
        }
    }

    @discardableResult private func publishEarlyResult(_ id: UUID, captureID: UUID, lease: DictationAccountSession) async throws -> Bool {
        let folder = files.folder(captureID, account: lease.accountIdentifier)
        let url = folder.appending(path: "results/\(id.uuidString).json")
        guard FileManager.default.fileExists(atPath: url.path), Self.hasRecoverableAudio(folder, id: captureID) else { return false }
        let capture = try LibraryFiles.read(DictationCapture.self, at: folder.appending(path: "capture.json"))
        guard capture.account?.accountIdentifier == lease.accountIdentifier else { return false }
        let data = try Data(contentsOf: url)
        let result = try LibraryFiles.decode(DictationResultVersion.self, from: data)
        guard result.id == id, result.captureID == captureID else { throw DictationLibraryError.invalidRecord(DictationLibrarySchema.resultName(id)) }
        guard capture.plan.archiveEnabled, result.sharesEarly else { return false }
        defer { staleCaptures.insert(captureID) }
        if !audioIsSlow, capture.originalSHA256 != nil, Self.sendsAsOne(capture.originalByteCount), uploads[captureID].map({ $0.results.contains(url.lastPathComponent) }) ?? true {
            do { return try await upload(Self.publication(at: folder, files: files), lease: lease) }
            catch is AudioTooSlow {
                if publishing { publishAgain = true } else { scheduleRetryUnlessPending() }
            }
        }
        return try await publish([DictationLibrarySchema.record(type: DictationLibrarySchema.resultRecordType, name: DictationLibrarySchema.resultName(id), payload: data, hash: LibraryFiles.hash(data))], lease: lease, folder: folder)
    }

    private static func hasRecoverableAudio(_ folder: URL, id: UUID) -> Bool {
        FileManager.default.fileExists(atPath: folder.appending(path: "original.caf").path)
            || ((try? folder.appending(path: "journal/\(id.uuidString)/audio.pcm").resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) >= 2
    }

    public func recentEvents() -> AsyncStream<Void> {
        observeAccount()
        if recentSignal == nil, let group = recentGroup {
            recentSignal = RecentSignal(name: group.notificationName) { [weak self] in
                Task { await self?.recentChanged() }
            }
        }
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            recentObservers[id] = continuation
            continuation.yield()
            continuation.onTermination = { [weak self] _ in Task { await self?.removeRecentObserver(id) } }
        }
    }

    private func removeRecentObserver(_ id: UUID) { recentObservers.removeValue(forKey: id) }

    private func recentChanged() {
        for observer in recentObservers.values { observer.yield() }
    }

    public func recentDictations(session lease: DictationAccountSession) async throws -> [RecentDictation] {
        let group = try readableRecentGroup()
        try requireConfirmed(lease)
        guard recentAllowed(lease) else { return [] }
        let generation = confirmation
        let items = try await RecentGroup.items(in: group.partition(lease.accountIdentifier), now: .now)
        try requireConfirmed(lease)
        guard generation == confirmation else { throw DictationLibraryError.accountChanged }
        guard recentAllowed(lease) else { return [] }
        return items.map(\.value)
    }

    public func copyRecentOriginal(for id: UUID, to destination: URL, session lease: DictationAccountSession) async throws -> Bool {
        let group = try readableRecentGroup()
        try requireConfirmed(lease)
        guard recentAllowed(lease) else { return false }
        let generation = confirmation
        let partition = group.partition(lease.accountIdentifier)
        guard let item = try await RecentGroup.items(in: partition, now: .now).first(where: { $0.captureID == id }) else { return false }
        try requireConfirmed(lease)
        guard try await RecentGroup.copyOriginal(item, in: partition, to: destination) else { return false }
        guard generation == confirmation, accountSession() == lease, confirmed, recentAllowed(lease) else {
            try? RecordingFileSystem.remove(destination)
            if generation != confirmation || accountSession() != lease || !confirmed { throw DictationLibraryError.accountChanged }
            return false
        }
        return true
    }

    public func setRecentSharingEnabled(_ enabled: Bool, session lease: DictationAccountSession) async throws {
        try validateAccountSession(lease)
        guard let group = recentGroup else {
            if recentConfigured { throw DictationLibraryError.recentSharingUnavailable }
            return
        }
        do {
            if enabled { try group.enable(account: lease.accountIdentifier, now: .now) }
            else { try group.purge(account: lease.accountIdentifier, explicitOff: true, now: .now) }
        } catch {
            recentFailure = DictationLibraryError(error)
            throw recentFailure ?? error
        }
        group.notify()
        recentChanged()
        if enabled { requestRecent(nil) }
    }

    private func readableRecentGroup() throws -> RecentGroup {
        guard let recentGroup else { throw recentConfigured ? DictationLibraryError.recentSharingUnavailable : DictationLibraryError.invalidConfiguration }
        return recentGroup
    }

    private func recentAllowed(_ lease: DictationAccountSession) -> Bool {
        guard let group = recentGroup, confirmed, session == lease, case .ready(let snapshot) = profile,
              snapshot.accountIdentifier == lease.accountIdentifier, snapshot.profile.archiveEnabled,
              let state = try? RecentGroup.state(in: group.partition(lease.accountIdentifier)) else { return false }
        return state.off == nil
    }

    private func profileObserved(_ snapshot: DictationProfileSnapshot, fetched: Bool) {
        defer { recentChanged() }
        guard let group = recentGroup else { return }
        do {
            if !snapshot.profile.archiveEnabled {
                guard fetched else { return }
                let changed = try group.purge(account: snapshot.accountIdentifier, explicitOff: true, now: .now)
                try group.confirmOff(account: snapshot.accountIdentifier, now: .now)
                if changed { group.notify() }
            } else if fetched {
                if try group.clearConfirmedOff(account: snapshot.accountIdentifier, fetchedAt: snapshot.refreshedAt) { group.notify() }
                requestRecent(nil)
            }
        } catch {
            recentFailure = DictationLibraryError(error)
        }
    }

    private func maintainRecent(account: String?) {
        guard let group = recentGroup else { return }
        do {
            if try group.maintain(account: account, now: .now) { group.notify() }
        } catch {
            recentFailure = DictationLibraryError(error)
        }
    }

    private func requestRecent(_ id: UUID?) {
        guard recentGroup?.sharing.publishes == true else { return }
        if let id { recentWork.insert(id) } else { recentReconcile = true }
        guard recentTask == nil else { return }
        recentTask = Task { [weak self] in await self?.drainRecent() }
    }

    private func drainRecent() async {
        defer { recentTask = nil }
        while !recentWork.isEmpty || recentReconcile {
            guard let group = recentGroup, let lease = session, recentAllowed(lease) else {
                recentWork = []
                recentReconcile = false
                return
            }
            var ids = Array(recentWork)
            recentWork = []
            if ids.isEmpty, recentReconcile {
                recentReconcile = false
                maintainRecent(account: lease.accountIdentifier)
                let cutoff = Date.now.addingTimeInterval(-RecentGroup.retention)
                do {
                    let summaries = try await indexedCaptures()
                    ids = summaries.filter { $0.account == lease.accountIdentifier && $0.startedAt >= cutoff }
                        .sorted { $0.startedAt > $1.startedAt }.prefix(RecentGroup.itemLimit).map(\.id)
                } catch {
                    recentFailure = DictationLibraryError(error)
                    return
                }
            }
            for id in ids {
                if !recentWork.isEmpty, !recentReconcile {
                    recentReconcile = true
                    break
                }
                do {
                    try await shareRecent(id, group: group, lease: lease)
                    recentFailure = nil
                } catch is CancellationError {
                    return
                } catch {
                    recentFailure = DictationLibraryError(error)
                }
            }
        }
    }

    private func shareRecent(_ id: UUID, group: RecentGroup, lease: DictationAccountSession) async throws {
        let account = lease.accountIdentifier
        let folder = files.folder(id, account: account)
        guard FileManager.default.fileExists(atPath: folder.appending(path: "capture.json").path) else { return }
        let capture = try LibraryFiles.read(DictationCapture.self, at: folder.appending(path: "capture.json"))
        guard capture.account?.accountIdentifier == account, capture.plan.archiveEnabled else { return }
        let selected = try LibraryFiles.results(in: folder).filter(\.sharesEarly).last
        let original = folder.appending(path: "original.caf")
        var audio: RecentItem.Audio?
        if let sha = capture.originalSHA256, let count = capture.originalByteCount, count > 0, FileManager.default.fileExists(atPath: original.path) {
            audio = RecentItem.Audio(byteCount: count, sha256: sha)
        }
        guard selected != nil || audio != nil else { return }
        let candidate = RecentItem(captureID: id, startedAt: capture.startedAt, source: capture.source,
            result: selected.map { RecentItem.Result(id: $0.id, createdAt: $0.createdAt, text: $0.text, model: $0.model, parentResultID: $0.parentResultID) }, audio: audio)
        let generation = confirmation
        guard recentAllowed(lease) else { return }
        guard case .committed(let textChanged, let reservation) = try group.prepare(candidate, account: account, now: .now) else { return }
        if textChanged { group.notify() }
        guard let reservation else { return }
        let staging = group.stagingURL(reservation, account: account)
        do { try await RecentGroup.stage(original, to: staging, audio: reservation.audio) }
        catch {
            try? group.release(reservation, account: account)
            throw error
        }
        guard generation == confirmation, recentAllowed(lease) else {
            try? RecordingFileSystem.remove(staging)
            try? group.release(reservation, account: account)
            return
        }
        if try group.install(reservation, staged: staging, account: account) { group.notify() }
    }

    private func verifiedSession() async throws -> DictationAccountSession {
        guard let lease = session else { throw DictationLibraryError.accountUnavailable }
        let attempt = confirmation
        let identity: String?
        do { identity = try await cloud.accountIdentifier() } catch { throw cloudError(error) }
        try validateAccountSession(lease)
        guard identity == lease.accountIdentifier else {
            if identity == nil { signedOut(); throw DictationLibraryError.accountUnavailable }
            accountDidChange()
            throw DictationLibraryError.accountChanged
        }
        if attempt == confirmation, case .unconfirmed = account {
            account = .confirmed(lease, profileFetched: false)
            recentChanged()
            startEarlyResults()
        }
        try requireConfirmed(lease)
        return lease
    }

    private func requireConfirmed(_ lease: DictationAccountSession) throws {
        try validateAccountSession(lease)
        guard confirmed else { throw DictationLibraryError.accountChanged }
    }

    private func findCaptureFolder(_ id: UUID) throws -> URL? {
        guard FileManager.default.fileExists(atPath: files.root.path) else { return nil }
        let partitions = try FileManager.default.contentsOfDirectory(at: files.root, includingPropertiesForKeys: [.isDirectoryKey])
        let matches = partitions.map { $0.appending(path: id.uuidString) }.filter { FileManager.default.fileExists(atPath: $0.appending(path: "capture.json").path) }
        guard matches.count <= 1 else { throw DictationLibraryError.contentConflict(id.uuidString) }
        return matches.first
    }

    private func captureFolder(_ id: UUID) throws -> URL {
        guard let folder = try findCaptureFolder(id) else { throw DictationLibraryError.invalidCapture(id) }
        return folder
    }

    private static func acknowledgements(_ folder: URL) throws -> Set<String> {
        let url = folder.appending(path: acknowledgementFile)
        return FileManager.default.fileExists(atPath: url.path) ? Set(try LibraryFiles.read([String].self, at: url)) : []
    }

    @concurrent private static func originalMatches(_ original: URL, byteCount: Int64, sha256: String?) async throws -> Bool {
        try Int64(original.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) == byteCount && LibraryFiles.hashFile(original) == sha256
    }

    @concurrent private static func stageChunk(of original: URL, offset: UInt64, byteCount: Int, to staging: URL) async throws -> String? {
        let input = try FileHandle(forReadingFrom: original)
        defer { try? input.close() }
        try input.seek(toOffset: offset)
        guard let bytes = try input.read(upToCount: byteCount), bytes.count == byteCount else { return nil }
        try bytes.write(to: staging, options: .atomic)
        return LibraryFiles.hash(bytes)
    }

    private struct ReleaseMarker: Codable { let releasedAt: Date }
    private struct ReceiptsReset: Error {}
    private struct AudioTooSlow: Error {}
    private static let releaseMarker = "released.json"
    private static let acknowledgementFile = "published.json"
    private static let verifiedAccountFile = "account.json"
    private static let sealWindow = Duration.seconds(2)
}
