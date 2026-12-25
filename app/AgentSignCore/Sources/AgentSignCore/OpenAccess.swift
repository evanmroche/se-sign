import Foundation

/// SSH access that this device approved and that still takes new logins. Nothing here can cancel
/// it, so it stays also when the owner removes the relay.
public struct OpenAccess: Codable, Equatable, Identifiable, Sendable {
    /// The ID of the request.
    public var id: String
    public var relay: String
    public var rk: String
    /// The key that signed the certificate.
    public var key: String
    /// The end of new logins. An open login can last longer.
    public var until: Date

    public init(id: String, relay: String, rk: String, key: String, until: Date) {
        self.id = id
        self.relay = relay
        self.rk = rk
        self.key = key
        self.until = until
    }

    /// Those that are not over, the first to end first.
    public static func open(_ list: [OpenAccess], now: Date) -> [OpenAccess] {
        list.filter { $0.until > now }.sorted { ($0.until, $0.id) < ($1.until, $1.id) }
    }

    /// The list with one more, and without those that are over.
    static func adding(_ a: OpenAccess, to list: [OpenAccess], now: Date) -> [OpenAccess] {
        open(list.filter { $0.id != a.id || $0.rk != a.rk } + [a], now: now)
    }
}
