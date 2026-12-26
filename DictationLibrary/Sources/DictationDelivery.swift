import Foundation
import SpeechKit

public struct DictationDelivery: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public internal(set) var savedAt: Date?
    public internal(set) var attemptedAt: Date?
    public internal(set) var textSentAt: Date?
    public internal(set) var sentAt: Date?
    public internal(set) var textReceivedAt: Date?
    public internal(set) var receivedAt: Date?
    public internal(set) var failedAt: Date?
    public internal(set) var lastError: String?

    init(id: UUID) { self.id = id }

    fileprivate var isDelivered: Bool { sentAt != nil || receivedAt != nil }
    fileprivate var firstSeenAt: Date { savedAt ?? textReceivedAt ?? receivedAt ?? attemptedAt ?? .distantPast }

    mutating func failed(_ error: any Error, at date: Date) {
        failedAt = date
        let error = DictationLibraryError(error)
        lastError = switch error {
        case .cloudFailure(let domain, let code), .storageFailure(let domain, let code): "\(domain) \(code)"
        default: Mirror(reflecting: error).children.first?.label ?? String(describing: error)
        }
    }
}

struct DeliveryJournal {
    static let file = "deliveries.json"
    private static let limit = 500

    private let url: URL
    private let capacity: LibraryCapacity
    private var entries: [UUID: DictationDelivery]

    init(root: URL, capacity: LibraryCapacity) {
        url = root.appending(path: Self.file)
        self.capacity = capacity
        entries = Dictionary(((try? LibraryFiles.read([DictationDelivery].self, at: url)) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { $1 })
    }

    var byteCount: Int64 { Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }

    var deliveries: [DictationDelivery] { entries.values.sorted { ($0.firstSeenAt, $0.id.uuidString) > ($1.firstSeenAt, $1.id.uuidString) } }

    mutating func update(_ ids: some Sequence<UUID>, _ change: (inout DictationDelivery) -> Void) {
        let before = entries
        for id in ids { change(&entries[id, default: DictationDelivery(id: id)]) }
        guard entries != before else { return }
        if entries.count > Self.limit {
            let kept = deliveries.sorted { !$0.isDelivered && $1.isDelivered }.prefix(Self.limit)
            entries = Dictionary(uniqueKeysWithValues: kept.map { ($0.id, $0) })
        }
        _ = try? capacity.writeBeyondLimit(deliveries, to: url)
    }
}
