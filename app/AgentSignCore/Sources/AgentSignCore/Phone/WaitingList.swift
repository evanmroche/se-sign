import Foundation

/// A request in the list of the home screen.
public struct WaitingRequest: Equatable, Identifiable {
    /// How the relay said that it ended. The row then stays for a moment.
    public struct End: Equatable {
        public var result: HistoryEntry.Result
        public var at: Date

        public init(_ result: HistoryEntry.Result, at: Date) {
            self.result = result
            self.at = at
        }
    }

    public var relay: Relay
    public var request: SignRequest
    /// The checks of the content. They do not look at the time.
    public var review: Review
    public var end: End?

    public var id: String { Self.id(rk: relay.rk, request.id) }
    static func id(rk: String, _ rid: String) -> String { "\(rk) \(rid)" }

    public init(relay: Relay, request: SignRequest, review: Review, end: End? = nil) {
        self.relay = relay
        self.request = request
        self.review = review
        self.end = end
    }
}

/// The open requests of all relays, the oldest first, and those that ended a moment ago.
public struct WaitingList: Equatable {
    /// How long an ended row stays with its result.
    static let endStays: TimeInterval = 5

    public private(set) var items: [WaitingRequest] = []

    public init(_ items: [WaitingRequest] = []) { self.items = Self.sorted(items) }

    public var open: [WaitingRequest] { items.filter { $0.end == nil } }

    private static func sorted(_ items: [WaitingRequest]) -> [WaitingRequest] {
        items.sorted { ($0.request.created, $0.id) < ($1.request.created, $1.id) }
    }

    /// Takes the whole list of one relay. Returns the requests that are not in it any more: they
    /// ended, and the list does not say how. They leave the rows until `ended` brings them back.
    mutating func took(_ list: [SignRequest], of relay: Relay, context: () -> CheckContext) -> [WaitingRequest] {
        let old = items.filter { $0.relay.rk == relay.rk }
        // A relay that lists one ID twice gets one row.
        var seen: Set<String> = []
        let requests = list.filter { seen.insert($0.id).inserted }
        var new: [WaitingRequest] = []
        // The context reads the keychain, so not for each empty list.
        if !requests.isEmpty {
            let context = context()
            new = requests.map { WaitingRequest(relay: relay, request: $0, review: Checks.content($0, relay: relay, context: context)) }
        }
        let gone = old.filter { !seen.contains($0.request.id) }
        items = Self.sorted(items.filter { $0.relay.rk != relay.rk } + new + gone.filter { $0.end != nil })
        return gone.filter { $0.end == nil }
    }

    mutating func ended(_ r: WaitingRequest, _ result: HistoryEntry.Result, at now: Date) {
        guard !items.contains(where: { $0.id == r.id }) else { return }
        var r = r
        r.end = .init(result, at: now)
        items = Self.sorted(items + [r])
    }

    /// Takes away the ended rows after their moment, and the requests whose time is over at a relay
    /// that does not answer. `silent`: those relays.
    mutating func sweep(now: Date, silent: Set<String>, clockAhead: (String) -> TimeInterval?) {
        let kept = items.filter { r in
            if let end = r.end { return !(Self.endStays...).contains(now.timeIntervalSince(end.at)) }
            return !silent.contains(r.relay.rk) || TimeLeft.untilExpiry(r.request, now: now, clockAhead: clockAhead(r.relay.rk) ?? 0) > 0
        }
        if kept.count != items.count { items = kept }
    }

    mutating func forget(_ rk: String) { items.removeAll { $0.relay.rk == rk } }
}
