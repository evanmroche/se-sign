import Foundation

/// What the service extension does with a push before it asks the relay (design: "Push").
public enum PushStep: Equatable {
    /// A paired relay names a request: get it, and write what it asks.
    case fetch(Relay, rid: String)
    /// `card`: a press and hold opens the card.
    case show(CardText.Banner, card: Bool)
    /// The text of the push stays. The keys cannot be read before the first unlock.
    case keep

    /// `sealed`: the push has a sealed part.
    public init(_ opened: PushWire.Opened, sealed: Bool, now: Date = Date()) {
        switch opened {
        case .request(_, _, let exp?) where sealed && TimeInterval(exp) <= now.timeIntervalSince1970: self = .show(.over, card: false)
        case .request(let relay, let rid, _): self = .fetch(relay, rid: rid)
        case .ended: self = .show(.over, card: false)
        // Only a paired relay can put its own text on the screen.
        case .unknown: self = .show(.unpaired, card: !sealed)
        case .empty: self = .show(.empty, card: false)
        case .unreadable: self = .keep
        }
    }
}

/// The text of a banner for a request, and the cleaning of the banners that need no answer any more.
public enum Banners {
    /// iOS gives the service extension about 30 seconds, and the request has 60. A late text helps
    /// nobody, so the banner comes without the details then.
    public static let fetchLimit: TimeInterval = 8

    public struct Fetched {
        public var banner: CardText.Banner
        /// The signed answer, for the card. Nil: the card gets it again.
        public var signed: SignedResponse?
    }

    /// Gets the request, checks it, and says what it asks.
    public static func fetch(_ rid: String, from client: RelayClient, limit: TimeInterval = fetchLimit,
                             context: @Sendable () -> CheckContext = { Store.checkContext() }) async -> Fetched {
        let relay = client.relay
        do {
            let signed = try await within(limit, relay: relay.name) { try await client.fetch(rid, within: limit) }
            return Fetched(banner: text(try signed.request(), asked: rid, relay: relay, context: context()), signed: signed)
        } catch {
            if let e = error as? RelayError, RelayTrouble(e, relay: relay.name) == .requestGone { return Fetched(banner: .over) }
            return Fetched(banner: .noFetch(relay: relay.name))
        }
    }

    /// The relay, but only once: some titles name it already.
    static func subtitle(_ b: CardText.Banner, relay: String?) -> String {
        guard let relay, b != .noFetch(relay: relay), b != .timeout(relay: relay) else { return "" }
        return relay
    }

    /// `asked`: the request that the push names.
    static func text(_ r: SignRequest, asked: String, relay: Relay, context: CheckContext) -> CardText.Banner {
        var v = Checks.content(r, relay: relay, context: context)
        if r.id != asked { v.refuse(.anotherRequest) }
        return CardText.banner(v, ended: RequestPhase(endOf: r))
    }
}

#if canImport(UserNotifications)
import UserNotifications

extension Banners {
    /// Writes the banner. `subtitle`: the relay, when a paired one asks.
    public static func write(_ b: CardText.Banner, relay: String? = nil, card: Bool = true, into c: UNMutableNotificationContent) {
        c.title = b.title
        c.subtitle = subtitle(b, relay: relay)
        c.body = b.body
        if b.quiet {
            c.sound = nil
            c.interruptionLevel = .passive
        }
        // The card opens only for its category.
        c.categoryIdentifier = card ? category : ""
    }

    public static let category = "SIGN_REQUEST"

    /// Removes the banner of one request: it was answered on another device, or it ended. The service
    /// extension does not always run, so a delivered push can still be sealed.
    public static func remove(rid: String, rk: String, done: (() -> Void)? = nil) {
        remove(where: { $0.rid == rid && $0.rk == rk }, done: done)
    }

    /// Removes every banner whose request has expired.
    public static func sweepExpired(now: Date = Date(), done: (() -> Void)? = nil) {
        remove(where: { $0.exp.map { TimeInterval($0) <= now.timeIntervalSince1970 } ?? false }, done: done)
    }

    private static func remove(where match: @escaping (PushWire.Fields) -> Bool, done: (() -> Void)?) {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { list in
            let keys = (try? NotifyKeys.all()) ?? [:]
            let ids = list.filter { PushWire.fields($0.request.content.userInfo, keys: keys).map(match) ?? false }.map(\.request.identifier)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
            done?()
        }
    }
}
#endif
