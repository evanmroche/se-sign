import Foundation

/// One line of the history, as a device stores it. The words come from `CardText` rules, so a stored
/// entry holds only what the card showed, and which of it was a claim.
public struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    public enum Result: Codable, Equatable, Sendable {
        case approved, denied, expired, refused, notConfirmed, notKnown, failed, ended
        case approvedOn(String), deniedOn(String)
        // Only on the Mac.
        case noTouch, noAnswer, noYubiKey, noMorePINs, notFetched
        case leftTo(String)
    }

    public enum Event: String, Codable, Sendable {
        case paired, removedRelay, trusted, removedHost, madeKey, deletedKey, replacedKeys
    }

    public struct Request: Codable, Equatable, Sendable {
        public var id: String
        /// The act on one line.
        public var act: String
        public var kind: RequestKind
        public var level: RiskLevel
        public var result: Result
        /// The reason of a refusal or a fault, in the words of the card.
        public var reason: String?
        public var relay: String
        public var rk: String
        /// This device's name, when the relay gave one.
        public var device: String?
        /// The key that was asked, and signed when the result is `approved`.
        public var key: String
        /// The time that was given, in seconds. Only for SSH access.
        public var granted: Int?
        /// The ID of the commit or tag that this device signed.
        public var signedID: String?
        /// When this device first saw the request.
        public var asked: Date
        /// Who asked: the account and the relay.
        public var from: CheckedRow?
        public var checkedTitle: String
        public var checked: [CheckedRow]
        public var claims: [ClaimRow]
        /// The final ID as a row of its own: nobody signed it, it comes from the signature.
        public var signedRow: CheckedRow? {
            signedID.map { CheckedRow(kind == .tag ? "Tag" : "Commit", $0, mono: true) }
        }
        /// The host key, when it was unknown, so it can still be trusted.
        public var unknownHostKey: String?
        /// How many requests this line stands for. Nil: one.
        public var count: Int?

        /// The act in the history. After an approval of SSH access, the time is the main fact.
        public var done: String { kind == .access ? granted.map { "Let \(relay) log in for \(CardText.time($0))" } ?? act : act }
    }

    public enum Content: Codable, Equatable, Sendable {
        case request(Request)
        /// The name of the relay, the host or the key. Empty for `replacedKeys`.
        case event(Event, String)
        /// A line from before this version, with its old time in it.
        case oldLine(String)
    }

    /// The approval of this device, and a signature that can have arrived. The relay makes neither alone.
    var hasSignature: Bool {
        if case .request(let r) = content { return r.result == .approved || r.result == .notConfirmed }
        return false
    }

    /// A line that a relay can write as often as it likes, with nobody at this device.
    private var canRepeat: Request? {
        guard case .request(let r) = content else { return nil }
        switch r.result {
        case .refused, .expired, .noAnswer, .notFetched, .ended, .approvedOn, .deniedOn, .leftTo: return r
        default: return nil
        }
    }

    /// Counts `other` on this line: the same end of a request of the same relay, less than a minute away.
    /// Requests that end together can arrive here in any order.
    func counting(_ other: HistoryEntry) -> HistoryEntry? {
        guard var mine = canRepeat, let new = other.canRepeat, mine.rk == new.rk, mine.result == new.result,
              abs(other.date.timeIntervalSince(date)) < 60 else { return nil }
        mine.count = (mine.count ?? 1) + (new.count ?? 1)
        var e = self
        e.content = .request(mine)
        return e
    }

    public var id: UUID
    /// When it ended. For an old line, the time of the move.
    public var date: Date
    public var content: Content

    public init(id: UUID = UUID(), date: Date, _ content: Content) {
        self.id = id
        self.date = date
        self.content = content
    }

    /// The longest text of one row that is kept: 500 entries must stay small.
    static let maxStored = 2_000

    /// An entry for a request that ended. `refused` keeps its reason by itself.
    public init(id: UUID = UUID(), date: Date, _ v: Review, request r: SignRequest, relay: Relay, result: Result,
                asked: Date, granted: Int? = nil, reason: String? = nil, signedID: String? = nil, words: DeviceWords, state: CardState? = nil) {
        var s = state ?? CardState(phase: .ready, timeLeft: 0, now: date)
        s.choices.showDetails = true
        let card = CardModel(v, relay: relay.name, state: s, words: words)
        // A card that ended has no times any more.
        s.phase = .ready
        let grant = CardModel(v, relay: relay.name, state: s, words: words).grants.first { $0.seconds == granted }?.rows.filter { $0.label == "Where" } ?? []
        let from = CardModel.fromRow(v, details: false)
        let files = card.files.map { [CheckedRow("Changes", CardText.filesChanged($0.count))] } ?? []
        var checked = grant + files + card.checked.filter { $0.label != "From" }
        for i in checked.indices { checked[i].value = CutText(ShownText.clean(checked[i].value.whole, max: Self.maxStored)) }
        let claims = card.claims.compactMap { row in
            Claim(row.value.text, max: Self.maxStored).map { ClaimRow(row.label, $0, second: row.second, mono: row.mono, detail: row.detail, steps: row.steps) }
        }
        let why = v.refusal.map { CardText.refusal($0, relay: relay.name, words).fact }
        self.init(id: id, date: date, .request(.init(
            id: r.id, act: CardText.oneLine(v), kind: v.kind, level: RiskLevel.of(v, picked: granted), result: result,
            reason: reason ?? why, relay: relay.name, rk: relay.rk, device: relay.device, key: r.key,
            granted: result == .approved ? granted : nil, signedID: result == .approved ? signedID ?? state?.signedID : nil, asked: asked, from: from, checkedTitle: card.checkedTitle,
            checked: checked, claims: claims, unknownHostKey: v.refusal == nil ? v.unknownHostKey : nil)))
    }

    /// The result for the phase in which a card ended. Nil: the request is still open.
    public static func result(_ p: RequestPhase) -> Result? {
        switch p {
        case .approved: return .approved
        case .denied: return .denied
        case .tooLate(let by): return by.map { .approvedOn($0) } ?? .approved
        case .elsewhere(.approve, let on): return on.map { .approvedOn($0) } ?? .approved
        case .elsewhere(.deny, let on): return on.map { .deniedOn($0) } ?? .denied
        case .expired: return .expired
        case .ended: return .ended
        case .timeUp(gaveUp: true): return .notKnown
        case .notConfirmed(timeOver: true): return .notConfirmed
        case .refused, .changed: return .refused
        default: return nil
        }
    }
}

public extension CardText {
    static func result(_ r: HistoryEntry.Result) -> String {
        switch r {
        case .approved: return "Approved"
        case .approvedOn(let d): return "Approved on \(device(d))"
        case .denied: return "Denied"
        case .deniedOn(let d): return "Denied on \(device(d))"
        case .expired: return "Expired"
        case .refused: return "Refused"
        case .notConfirmed: return "Signed, not confirmed"
        case .notKnown: return "Not known"
        case .failed: return "Failed"
        case .ended: return "Ended"
        case .noTouch: return "No touch on the YubiKey"
        case .noAnswer: return "No answer at this Mac"
        case .noYubiKey: return "YubiKey not plugged in"
        case .noMorePINs: return "Two PIN tries failed"
        case .notFetched: return "Could not get the request"
        case .leftTo(let d): return "Left to \(d.components(separatedBy: ", ").map(device).joined(separator: ", "))"
        }
    }

    /// Green only for an approval here, red only for a refusal.
    static func tone(_ r: HistoryEntry.Result) -> Tone {
        switch r {
        case .approved: return .ok
        case .refused: return .danger
        case .failed, .notConfirmed, .noTouch, .noYubiKey, .noMorePINs, .notFetched: return .notice
        case .approvedOn, .denied, .deniedOn, .expired, .notKnown, .ended, .noAnswer, .leftTo: return .gray
        }
    }

    static func symbol(_ r: HistoryEntry.Result) -> Symbols {
        switch r {
        case .approved, .approvedOn: return .approved
        case .denied, .deniedOn: return .denied
        case .expired, .noAnswer: return .expired
        case .notKnown: return .notKnown
        case .ended, .leftTo: return .ended
        case .refused: return .danger
        case .failed, .notConfirmed, .noTouch, .noYubiKey, .noMorePINs, .notFetched: return .notice
        }
    }

    static func event(_ e: HistoryEntry.Event, _ name: String) -> String {
        switch e {
        case .paired: return "Paired \(name)"
        case .removedRelay: return "Removed \(name)"
        case .trusted: return "Trusted \(name)"
        case .removedHost: return "Removed host \(name)"
        case .madeKey: return "Made key \(name)"
        case .deletedKey: return "Deleted key \(name)"
        case .replacedKeys: return "Replaced all keys"
        }
    }

    /// The two lines of a row: the act, then the result and the relay. `withKey`: the Mac names the
    /// key that signed.
    static func history(_ e: HistoryEntry, withKey: Bool = false) -> (title: String, second: String?) {
        switch e.content {
        case .oldLine(let text): return (ShownText.oneLine(text), nil)
        case .event(let event, let name): return (Self.event(event, ShownText.oneLine(name)), nil)
        case .request(let r):
            let key = withKey && r.result == .approved ? " with \(r.key)" : ""
            let more = r.count.map { ", \($0) requests in a minute" } ?? ""
            return (r.done, "\(result(r.result))\(key), \(r.relay)\(more)")
        }
    }
}
