import Foundation

/// How this device writes a time.
public struct TimeWords: Equatable {
    public var now: Date
    public var locale: Locale
    public var timeZone: TimeZone

    public init(now: Date = Date(), locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) {
        self.now = now
        self.locale = locale
        self.timeZone = timeZone
    }

    public func clock(_ d: Date) -> String { CardText.clock(d, locale: locale, timeZone: timeZone) }
    public func date(_ d: Date) -> String { CardText.date(d, locale: locale, timeZone: timeZone) }

    func isToday(_ d: Date) -> Bool {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = timeZone
        return c.isDate(d, inSameDayAs: now)
    }

    /// The clock time, with the date when it was not today.
    public func moment(_ d: Date) -> String { isToday(d) ? clock(d) : "\(date(d)), \(clock(d))" }
}

/// Where this copy of the app comes from, and how long it opens.
public struct AppLife: Equatable, Sendable {
    public enum Channel: String, Sendable { case xcode, testflight, appstore }

    public var version: String
    public var channel: Channel
    public var ends: Date?
    /// When the profile of a build from Xcode was made.
    public var began: Date?

    public init(version: String, channel: Channel = .testflight, ends: Date? = nil, began: Date? = nil) {
        self.version = version
        self.channel = channel
        self.ends = ends
        self.began = began
    }

    /// `build`: nil while the channel is not known. The app then counts as one from TestFlight.
    public init(version: String, build: AppBuild?, began: Date?) {
        self.init(version: version, channel: build.flatMap { Channel(rawValue: $0.channel) } ?? .testflight,
                  ends: build?.ends.map { Date(timeIntervalSince1970: TimeInterval($0)) }, began: began)
    }
}

/// What iOS lets this app do with a banner.
public struct NoticeSettings: Equatable, Sendable {
    public enum Permission: Sendable { case notAsked, denied, allowed }

    public var permission: Permission
    /// False: iOS shows notifications in Notification Center only.
    public var banners: Bool
    public var timeSensitive: Bool

    public init(_ permission: Permission, banners: Bool = true, timeSensitive: Bool = true) {
        self.permission = permission
        self.banners = banners
        self.timeSensitive = timeSensitive
    }
}

/// What the app knows about one relay.
public struct RelayState: Equatable, Identifiable {
    public var relay: Relay
    /// False: no answer and no error since the app started.
    public var isChecked: Bool
    public var fault: RelayFault?
    public var lastAnswer: Date?
    public var banners: BannerState
    public var addressMissing: Date?
    public var keysMissing: Date?
    public var keyFault: RelayFault?
    /// The keys that the relay does not have as they are now. Nil: not known.
    public var unsentKeys: [String]?
    public var status: RelayStatus?
    /// A program asked through it, now or before.
    public var hasAsked: Bool
    public var id: String { relay.rk }

    public init(relay: Relay, isChecked: Bool = true, fault: RelayFault? = nil, lastAnswer: Date? = nil, banners: BannerState = .on,
                addressMissing: Date? = nil, keysMissing: Date? = nil, keyFault: RelayFault? = nil, unsentKeys: [String]? = nil,
                status: RelayStatus? = nil, hasAsked: Bool = true) {
        self.relay = relay
        self.isChecked = isChecked
        self.fault = fault
        self.lastAnswer = lastAnswer
        self.banners = banners
        self.addressMissing = addressMissing
        self.keysMissing = keysMissing
        self.keyFault = keyFault
        self.unsentKeys = unsentKeys
        self.status = status
        self.hasAsked = hasAsked
    }

    /// Why this iPhone cannot use the relay. Nil: it can, or nobody asked yet.
    public var trouble: RelayTrouble? {
        if status?.needsNewerApp == true { return .relayIsNewer }
        return fault?.trouble(relay: relay.name)
    }

    public var isAway: Bool { trouble?.isNoAnswer == true }
}

extension RelayTrouble {
    /// No route to the relay answered. The other troubles are an answer that says why.
    public var isNoAnswer: Bool {
        switch self {
        case .noAnswer, .offline, .notReached, .localNetworkBlocked, .maybeLocalNetwork: return true
        default: return false
        }
    }
}

/// Everything that the home screen and its pages show, at one moment. Pure, so a sample needs no relay.
public struct HomeSnapshot: Equatable {
    /// Did the keychain say which keys there are? Before the first unlock after a restart it cannot, and
    /// that does not mean that a key is missing.
    public enum KeyReading: Sendable { case done, notYet, failed }

    public var deviceName: String
    public var words: DeviceWords
    public var keys: PhoneKeys
    public var keyReading: KeyReading
    public var relays: [RelayState]
    public var waiting: [WaitingRequest]
    /// This device's clock minus the clock of a relay, by rk.
    public var clockAhead: [String: TimeInterval]
    public var access: [OpenAccess]
    /// How many times this iPhone gave SSH access until now.
    public var accessGiven: Int
    /// Nil: not known yet.
    public var notices: NoticeSettings?
    public var app: AppLife
    public var trustedHosts: Int
    public var historyEntries: Int
    public var setupState: SetupState
    /// The names of the keys that are not installed yet.
    public var keysToInstall: [String]
    public var time: TimeWords

    public init(deviceName: String = "iPhone", words: DeviceWords = .iPhone, keys: PhoneKeys, keyReading: KeyReading = .done, relays: [RelayState] = [], waiting: [WaitingRequest] = [],
                clockAhead: [String: TimeInterval] = [:], access: [OpenAccess] = [], accessGiven: Int = 0,
                notices: NoticeSettings? = NoticeSettings(.allowed), app: AppLife, trustedHosts: Int = 0, historyEntries: Int = 0,
                setupState: SetupState = SetupState(), keysToInstall: [String] = [], time: TimeWords = TimeWords()) {
        self.deviceName = deviceName
        self.words = words
        self.keys = keys
        self.keyReading = keyReading
        self.relays = relays
        self.waiting = waiting
        self.clockAhead = clockAhead
        self.access = access
        self.accessGiven = accessGiven
        self.notices = notices
        self.app = app
        self.trustedHosts = trustedHosts
        self.historyEntries = historyEntries
        self.setupState = setupState
        self.keysToInstall = keysToInstall
        self.time = time
    }

    /// Nil: the home screen shows.
    public var setup: SetupModel? { setupState.isOpen ? SetupModel(setupState, keysReady: keys.isReady || keyReading == .notYet, relays: relays, notices: notices) : nil }

    // MARK: Rows

    public struct WaitingRow: Equatable, Identifiable {
        public var id: String
        public var symbol: Symbols
        /// `danger` for High and Refused, `notice` for Notice, else `plain`: no mark.
        public var tone: Tone
        public var act: String
        /// The relay, then the danger in a few words.
        public var second: String
        /// The time left, or how the request ended.
        public var trailing: String
        public var hasEnded: Bool
        public var spoken: String
    }

    public var waitingRows: [WaitingRow] {
        waiting.map { w in
            let level = RiskLevel.of(w.review), act = CardText.oneLine(w.review)
            let second = [w.relay.name, CardText.shortDanger(w.review)].compactMap { $0 }.joined(separator: ", ")
            let left = TimeLeft.untilExpiry(w.request, now: time.now, clockAhead: clockAhead[w.relay.rk] ?? 0)
            let result = w.end.map { CardText.result($0.result) }
            return WaitingRow(id: w.id, symbol: w.end.map { CardText.symbol($0.result) } ?? CardText.symbol(w.review.kind),
                              tone: w.end.map { CardText.tone($0.result) } ?? (level >= .high ? .danger : level == .routine ? .plain : .notice),
                              act: act, second: second, trailing: result ?? CardText.timeLeft(left), hasEnded: w.end != nil,
                              spoken: "\(act), \(second), \(result ?? CardText.spokenTimeLeft(left))")
        }
    }

    /// In place of the rows, when there are none. Nil: a relay does not answer, and the status says it.
    public var waitingText: String? {
        guard !waiting.contains(where: { $0.end == nil }), !relays.isEmpty else { return nil }
        let asked = relays.filter { !$0.isChecked }.count
        if asked > 0 { return "Asking \(asked) relay\(asked == 1 ? "" : "s")" }
        return relays.contains { $0.trouble != nil } ? nil : "No requests waiting"
    }

    public struct AccessRow: Equatable, Identifiable {
        public var rk, rid: String
        public var title, second, left: String
        public var id: String { "\(rk) \(rid)" }
    }

    public var accessRows: [AccessRow] {
        OpenAccess.open(access, now: time.now).map { a in
            let minutes = max(1, Int((a.until.timeIntervalSince(time.now) / 60).rounded(.up)))
            return AccessRow(rk: a.rk, rid: a.id, title: "\(a.relay) can log in", second: "New logins until \(time.clock(a.until))",
                             left: minutes < 60 ? "\(minutes) min" : minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min")
        }
    }

    /// Under the access rows, for the first 3 times. Later it is behind `accessHelpLink`.
    public var accessFooter: Words? {
        let names = Set(accessRows.map(\.title)).count == 1 ? OpenAccess.open(access, now: time.now).first?.relay : nil
        guard accessGiven <= 3, !accessRows.isEmpty else { return nil }
        return Words(.plain, "To close the connection now, run this on \(names ?? "the relay"):",
                     command: "agent-sign-lock")
    }

    public static let accessHelpLink = "How to stop it…"

    public struct RelayRow: Equatable, Identifiable {
        public var id: String
        public var name: String
        public var tone: Tone
        public var text: String
    }

    public var relayRows: [RelayRow] {
        relays.map { r in
            let (tone, text) = relayText(r)
            return RelayRow(id: r.id, name: r.relay.name, tone: tone, text: text)
        }
    }

    private func relayText(_ r: RelayState) -> (Tone, String) {
        if let t = r.trouble {
            switch t {
            case _ where t.isNoAnswer: return (.notice, "Cannot reach. " + lastAnswer(r))
            case .unpaired: return (.danger, "Does not know this iPhone. Pair it again.")
            case .wrongSigner: return (.danger, "The answer is not from \(r.relay.name).")
            case .relayIsNewer: return (.notice, "Runs a newer Agent Sign. Update this app.")
            case .relayIsOlder: return (.notice, "Needs an update")
            default:
                let w = CardText.trouble(t, relay: r.relay.name, .iPhone)
                return (w.tone, w.fact)
            }
        }
        if !r.isChecked { return (.busy, "Checking") }
        if r.relay.keysStale == true { return (.notice, "Has an old key list") }
        return (.ok, "Connected")
    }

    func lastAnswer(_ r: RelayState) -> String { r.lastAnswer.map { "Last answer \(time.moment($0))" } ?? "Never answered" }

    public struct KeyRow: Equatable, Identifiable {
        public var id: String
        public var name: String
        public var tone: Tone
        /// Only for trouble.
        public var text: String?
        public var symbol: Symbols
    }

    public var keyRows: [KeyRow] {
        guard keyReading == .done else { return [] }
        return keys.rows.map { e in
            let trouble = Self.keyTrouble(e.state)
            return KeyRow(id: e.id, name: e.key.label, tone: trouble == nil ? .ok : .danger, text: trouble, symbol: Self.symbol(e.key.kind))
        }
    }

    public static func symbol(_ k: KeyKind?) -> Symbols {
        switch k {
        case .login?: return .login
        case .git?: return .commit
        case .sshCA?: return .access
        case nil: return .key
        }
    }

    /// Did a request come from every relay? For the page that connects the agent.
    public var agentLine: StateLine? {
        guard let last = relays.last else { return nil }
        if let r = relays.first(where: { !$0.hasAsked }) { return StateLine(.busy, "Waiting for the first request", relays.count > 1 ? "From \(r.relay.name)" : nil) }
        return StateLine(.ok, relays.count > 1 ? "Your agents are connected" : "\(last.relay.name) is connected")
    }

    /// Under the row that opens the steps. Nil: every key is where it belongs, so there is no row.
    public var installText: String? {
        let n = openInstalls.count
        guard n > 0 else { return nil }
        return n == 1 ? "1 key is not installed yet" : "\(n) keys are not installed yet"
    }

    /// The keys that the owner still installs. The SSH access key is a choice.
    var openInstalls: [PhoneKey] {
        guard keyReading == .done else { return [] }
        return keys.signing.filter { $0.state == .works && $0.key.kind != .sshCA && keysToInstall.contains($0.key.raw) }.map(\.key)
    }

    /// The keys that work and that the owner put in place.
    var installedKeys: [PhoneKey] {
        keys.signing.filter { $0.state == .works && !keysToInstall.contains($0.key.raw) }.map(\.key)
    }

    /// `New key…` is the last row only when no key has trouble.
    public var canAddKey: Bool { keys.isReady && keyReading == .done && keyRows.allSatisfy { $0.text == nil } }

    static func keyTrouble(_ s: PhoneKeys.Entry.State) -> String? {
        switch s {
        case .works: return nil
        case .dead: return "Does not work"
        case .missing: return "Missing"
        case .unsafe: return "Not protected"
        }
    }
}

extension CardText {
    /// The worst danger of a request in a few words, after the relay in a list. Nil: nothing stands out.
    static func shortDanger(_ v: Review) -> String? {
        for n in Notice.all(v) {
            switch n {
            case .refused: return "refused"
            case .unknownHost: return "unknown host key"
            case .differentKey: return "different host key"
            case .forwardedAgent: return "forwarded agent"
            case .release: return "release"
            case .unusualUser: return "unusual user name"
            default: continue
            }
        }
        return nil
    }
}
