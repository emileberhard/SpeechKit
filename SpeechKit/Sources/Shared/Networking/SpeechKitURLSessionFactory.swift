import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

package enum SpeechKitURLSessionFactory {
    enum SessionKind: Sendable {
        case realtime
        case batch
    }

    private static let realtime = URLSession(configuration: configuration(for: .realtime))
    private static let batch = URLSession(configuration: configuration(for: .batch))

    static func realtimeSession(for access: SpeechProviderAccess) -> URLSession {
        session(.realtime, for: access)
    }

    package static func batchSession(for access: SpeechProviderAccess) -> URLSession {
        session(.batch, for: access)
    }

    private static func session(_ kind: SessionKind, for access: SpeechProviderAccess) -> URLSession {
        #if !os(Linux)
        if let transport = access.transport {
            return transport.session(kind) { configuration(for: kind) }
        }
        #endif
        switch kind {
        case .realtime: return realtime
        case .batch: return batch
        }
    }

    private static func configuration(for kind: SessionKind) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        #if !os(Linux)
        configuration.waitsForConnectivity = true
        #endif
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        switch kind {
        case .realtime:
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 60 * 60
        case .batch:
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 10 * 60
        }
        return configuration
    }
}
