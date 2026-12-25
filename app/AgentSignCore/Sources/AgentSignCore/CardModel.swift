import Foundation

/// Where a request is, on every device. Only a signed answer of the relay may set `approved`,
/// `denied`, `elsewhere`, `tooLate`, `expired` and `ended`. This device's clock may only set
/// `timeUp`, and `notConfirmed(timeOver: true)`.
public enum RequestPhase: Equatable, Sendable {
    public enum Answer: String, Sendable { case approve, deny }
    /// What the owner must do now.
    public enum Waiting: String, Sendable { case biometry, password, yubiKey }

    case loading
    case loadFailed(RelayTrouble)
    case notReady
    case ready
    case waitingForOwner(Waiting)
    case sending(Answer)
    case approved
    case denied
    case denyNotSent
    /// The Deny came after an approval. `by`: the other device, or nil for this one.
    case tooLate(by: String?)
    /// Answered on another device, or on this one without this card (nil).
    case elsewhere(Answer, on: String?)
    /// `gaveUp`: the relay did not say how it ended.
    case timeUp(gaveUp: Bool)
    case expired
    case ended(EndReason)
    case signFailed(SignTrouble)
    /// A signature went out, and no answer came back.
    case notConfirmed(timeOver: Bool)
    case refused
    /// The relay sent other content while the card was open.
    case changed
    // Only on the Mac.
    case pin(PINStep)
    case noYubiKey(key: String)
    // Only on the iPhone.
    case notPaired
    /// The keys cannot be read before the first unlock.
    case deviceLocked

    /// True when nothing can change any more, so the card may close.
    public var isEnd: Bool {
        switch self {
        case .approved, .denied, .tooLate, .elsewhere, .expired, .ended, .timeUp(gaveUp: true),
             .notConfirmed(timeOver: true), .notPaired, .deviceLocked: return true
        default: return false
        }
    }

    /// How the relay says that a request ended. Nil: it is still open. `sent`: the answer that this
    /// device sent, if any.
    public init?(endOf r: SignRequest, sent: Answer? = nil) {
        func on(_ word: String) -> String? {
            guard let text = r.result, text.hasPrefix("\(word) on ") else { return nil }
            return CardText.device(String(text.dropFirst(word.count + 4)))
        }
        switch r.state {
        case "pending": return nil
        // The relay gives these two states only for an answer of this device. An earlier try can
        // have arrived without its reply.
        case "approved":
            self = sent == .approve ? .approved : sent == .deny ? .tooLate(by: nil) : .elsewhere(.approve, on: nil)
        case "denied":
            self = sent == .deny ? .denied : .elsewhere(.deny, on: nil)
        case "expired":
            // Not "Nothing was signed" when a signature left this device.
            self = sent == .approve ? .notConfirmed(timeOver: true) : .expired
        case "failed":
            if let d = on("approved") {
                self = sent == .deny ? .tooLate(by: d) : .elsewhere(.approve, on: d)
            } else if let d = on("denied") {
                self = .elsewhere(.deny, on: d)
            } else {
                switch r.result {
                case "key removed": self = .ended(.keyRemoved)
                case "unpaired": self = .ended(.deviceRemoved)
                case "pairing changed": self = .ended(.pairingChanged)
                case "client went away": self = .ended(.clientLeft)
                case "relay stopped": self = .ended(.relayStopped)
                default: self = .ended(.other(Claim(r.result)))
                }
            }
        default: self = .ended(.other(Claim([r.state, r.result ?? ""].joined(separator: " "))))
        }
    }
}

/// The time that is left, in whole seconds. 0 means that the time is over here, and no more: only
/// the relay knows how the request ended.
public enum TimeLeft {
    /// A relay that sends absurd numbers must not stop the app.
    private static let longest: TimeInterval = 24 * 3600

    /// How long the relay gives the request.
    public static func window(_ r: SignRequest, limit: TimeInterval = .infinity) -> TimeInterval {
        min(max(0, TimeInterval(r.expires) - TimeInterval(r.created)), limit, longest)
    }

    /// The Mac counts from the first sight, by its own clock.
    public static func sinceFirstSeen(_ r: SignRequest, first: Date, now: Date, limit: TimeInterval) -> Int {
        whole(window(r, limit: limit) - now.timeIntervalSince(first), r, limit)
    }

    /// The iPhone counts to the end that the relay gives. `clockAhead`: this device's clock minus
    /// the relay's, from the `Date` of its last signed answer.
    public static func untilExpiry(_ r: SignRequest, now: Date, clockAhead: TimeInterval) -> Int {
        whole(TimeInterval(r.expires) - (now.timeIntervalSince1970 - clockAhead), r, .infinity)
    }

    /// Rounded up, so 0 never shows early.
    private static func whole(_ s: TimeInterval, _ r: SignRequest, _ limit: TimeInterval) -> Int {
        s.isFinite ? Int(min(max(0, s), window(r, limit: limit)).rounded(.up)) : 0
    }
}

/// A long text of the card that the owner can open with "Show all". `subjectOpened` is not one of
/// them, because Approve waits for it.
public enum CardFold: Hashable, Sendable {
    case message
    /// The files that a commit changes.
    case files
    /// The label of the row.
    case checked(String), claim(String)
}

/// What the owner did on this card. Each new card starts with a new value: nothing is remembered.
public struct CardChoices: Equatable, Sendable {
    /// Nil: the shortest time.
    public private(set) var time: Int?
    public private(set) var switches: Set<Danger> = []
    public var showDetails: Bool
    /// "Show all" of the subject or the tag name was opened.
    public var subjectOpened = false
    /// The other long texts that were opened.
    public var opened: Set<CardFold> = []
    /// The end of the last notice was on the screen. The view sets this to false when the notices
    /// do not fit.
    public var warningsSeen = true

    public init(showDetails: Bool = false) { self.showDetails = showDetails }

    /// A new time needs its own switch.
    public mutating func pick(_ seconds: Int) {
        time = seconds
        switches.subtract([.access4h, .access8h])
    }

    public mutating func set(_ d: Danger, _ on: Bool) {
        if on { switches.insert(d) } else { switches.remove(d) }
    }
}

/// What the card needs to know next to the review.
public struct CardState: Equatable, Sendable {
    public var phase: RequestPhase
    /// Whole seconds, from `TimeLeft`.
    public var timeLeft: Int
    public var now: Date
    public var choices = CardChoices()
    /// Other requests that wait behind this one.
    public var waiting = 0
    /// From `RequestCount`: this is the n-th request of the relay in 5 minutes.
    public var requestNumber = 1
    /// From `RecentDenials`.
    public var deniedMinutesAgo: Int?
    /// Why the last try did not sign, when the card came back.
    public var notSigned: SignTrouble?
    /// The owner trusted the host key while this card was open.
    public var trustedNow = false
    /// The end time in the certificate that was signed.
    public var accessUntil: Date?
    /// The ID that git gives the commit or tag with this device's signature. It shows after the approval.
    public var signedID: String?
    /// The footer needs its own `Close`: a panel, or a sheet without one.
    public var canClose = false
    /// With VoiceOver no card closes by itself.
    public var voiceOver = false
    /// The desk card has the keyboard.
    public var hasKeyboard = false
    /// The owner still types in another app.
    public var typing = false
    /// The desk card takes no answer yet, so every button that answers is off.
    public var holds = false
    /// Deny on the desk card, while only Approve waits for a look at another time.
    public var denyWorks = false
    public var locale = Locale.current
    /// The one of the process, which is the one of the device. The samples set it.
    public var timeZone = NSTimeZone.default
    /// What the owner uses to sign this request. It gives Approve its symbol.
    public var signsWith = RequestPhase.Waiting.biometry

    public init(phase: RequestPhase, timeLeft: Int, now: Date) {
        self.phase = phase
        self.timeLeft = timeLeft
        self.now = now
    }
}

/// A row that this device checked, or set itself. It takes plain text, never a `Claim`.
public struct CheckedRow: Equatable, Codable, Sendable {
    public var label: String
    public var value: CutText
    /// The gray line under the value.
    public var second: String?
    public var mono: Bool
    /// Only with details on.
    public var detail: Bool

    public init(_ label: String, _ value: String, _ second: String? = nil, mono: Bool = false, detail: Bool = false) {
        self.label = label
        self.value = CutText(value)
        self.second = second
        self.mono = mono
        self.detail = detail
    }

    public var spoken: String { [label, value.shown, second].compactMap { $0 }.joined(separator: ", ") }
}

/// Everything that a view of the approval card draws, on both devices. A pure function of the
/// review and the state, so the tests see what the owner sees. Views decide nothing.
public struct CardModel: Equatable {
    public struct Header: Equatable {
        public var symbol: Symbols
        public var kind: String
        /// Nil when no paired relay sent the request.
        public var relay: String?
        public var spoken: String { [kind, relay].compactMap { $0 }.joined(separator: ", ") }
    }

    /// The text that the agent chose, under our own sentence.
    public struct Subject: Equatable {
        /// Without quotes. The view adds them, or draws the text gray when `isMissing`.
        public var text: CutText
        public var isMissing: Bool
        public var opened: Bool
        /// With its curly quotes, as drawn.
        public var drawn: String { isMissing ? text.whole : "“\(opened ? text.whole : text.shown)”" }
    }

    public struct Act: Equatable {
        public var lines: [String]
        public var subject: Subject?
        public var spoken: String { (lines + [subject?.drawn].compactMap { $0 }).joined(separator: " ") }
    }

    public struct Switch: Equatable {
        public var danger: Danger
        public var text: String
        public var isOn: Bool
        public var isEnabled: Bool
    }

    public struct NoticeItem: Equatable {
        public var level: RiskLevel
        public var fact: String
        public var sentence: String?
        /// The sentence is a name of the request, drawn in the monospaced font.
        public var mono = false
        /// What to do, under a name.
        public var advice: String?
        /// Nil: no switch, or the request is over.
        public var toggle: Switch?
        public var spoken: String { [fact, sentence, advice].compactMap { $0 }.joined(separator: ". ") }
    }

    public struct Time: Equatable {
        public var seconds: Int
        public var text: String
        public var spoken: String
        public var isPicked: Bool
        public var isEnabled: Bool
    }

    /// The block under the times, for one of them. The view gives all of them the height of the
    /// tallest, so a new time moves nothing.
    public struct Grant: Equatable {
        public var seconds: Int
        public var isShown: Bool
        /// The act for this time, so that the view can keep room for the longest one.
        public var act: [String]
        public var rows: [CheckedRow]
        public var notice: NoticeItem?
    }

    public struct Button: Equatable {
        public enum Action: String, Sendable {
            case deny, approve, denyAgain, tryAgain, checkAgain, unlock, cancel, close, openApp, openSettings, copyPath
        }
        public enum Look: String, Sendable { case primary, neutral, strong, outline }

        public var action: Action
        public var text: String
        public var spoken: String
        public var look: Look
        public var isReady: Bool
        /// The keys that press it while the desk card has the keyboard, for a small sign on it.
        public var keys: [Key] = []
        public enum Key: String, Sendable { case esc, enter }
        /// Only on Approve. The view leaves it out when there is no room.
        public var symbol: Symbols?
        /// Fixed, whatever the text says.
        public var identifier: String { "card.\(action.rawValue.lowercased())" }

        init(_ action: Action, _ text: String, _ look: Look = .neutral, spoken: String? = nil, isReady: Bool = true, symbol: Symbols? = nil) {
            self.action = action
            self.text = text
            self.spoken = spoken ?? text
            self.look = look
            self.isReady = isReady
            self.symbol = symbol
        }
    }

    public struct Result: Equatable {
        /// Nil: the mark of an approval, or a spinner.
        public var symbol: Symbols?
        public var words: Words

        init(symbol: Symbols?, words: Words) {
            self.symbol = symbol
            self.words = words
        }

        /// The result of a step that is no request. The mark of an approval never stands for it.
        public init(_ words: Words) {
            let s: Symbols
            switch words.tone {
            case .ok: s = .approved
            case .danger: s = .danger
            default: s = .notice
            }
            self.init(symbol: s, words: words)
        }
    }

    public struct Footer: Equatable {
        /// "48 s left", while the time counts.
        public var time: String?
        public var spokenTime: String?
        /// 15 s or less: stronger, never red.
        public var isShort = false
        /// The one gray text at the right.
        public var right: String?
        public var result: Result?
        public var buttons: [Button] = []
        public var link: String?
        /// What Return does now. Nil: nothing.
        public var returnKey: Button.Action?
        /// Seconds until the card closes by itself. Nil: it stays.
        public var closesAfter: TimeInterval?
    }

    public private(set) var header: Header
    public private(set) var act: Act?
    public private(set) var level: RiskLevel
    /// Under the act, the worst first. The notice of a long access is in `grants`.
    public private(set) var notices: [NoticeItem] = []
    /// The one line that names the notices when they do not fit.
    public private(set) var pinnedLine: String?
    public private(set) var times: [Time] = []
    public private(set) var grants: [Grant] = []
    /// The gray line under the grant.
    public private(set) var sessionsLine: String?
    public private(set) var checkedTitle: String
    /// Who asks, when it needs a group of its own, with `fromTitle`. In a login it is the first of
    /// `checked`.
    public private(set) var from: CheckedRow?
    public private(set) var fromTitle: String
    /// The whole message, one item for each line. The view folds it after `foldedLines`.
    public private(set) var message: [String] = []
    public static let foldedLines = 6
    /// The files that a commit changes. Nil: nobody knows, and the row `Changes` says so.
    public private(set) var files: [FileLine]?
    /// The rows to draw now.
    public private(set) var checked: [CheckedRow] = []
    public private(set) var trustLink: String?
    public private(set) var claims: [ClaimRow] = []
    /// The technical text of a refusal or an error, only with details on.
    public private(set) var reason: CheckedRow?
    /// True when details show something more, so the link must be there.
    public private(set) var hasDetails = false
    public private(set) var detailsLink: String
    /// Details are on.
    public private(set) var showsDetails: Bool
    private let opened: Set<CardFold>
    public internal(set) var footer = Footer()
    /// The act on one line, for a small panel, a list or a title.
    public private(set) var oneLine: String

    /// True when a long text shows whole.
    public func isOpen(_ f: CardFold) -> Bool { showsDetails || opened.contains(f) }

    public var approve: Button? { footer.buttons.first { $0.action == .approve } }

    /// Leaves only what an invented request can do: Deny. No Approve, no key to trust, and no link to the help.
    mutating func becomeDemo() {
        footer.buttons.removeAll { $0.action != .deny }
        footer.link = nil
        footer.closesAfter = nil
        trustLink = nil
    }

    /// `review`: nil while the request loads, and for one that nobody can check.
    public init(_ review: Review?, relay: String, state s: CardState, words w: DeviceWords) {
        let phase = Self.shown(review, s)
        var review = review
        if phase == .changed { review?.refuse(.changed) }
        let kind = review?.kind ?? .unknown
        header = .init(symbol: CardText.symbol(kind), kind: CardText.kind(kind), relay: phase == .notPaired ? nil : relay)
        level = .routine
        checkedTitle = CardText.checkedTitle(kind, w)
        fromTitle = CardText.checkedTitle(.unknown, w)
        showsDetails = s.choices.showDetails
        opened = s.choices.opened
        detailsLink = s.choices.showDetails ? CardText.hideDetails : CardText.showDetails
        oneLine = review.map(CardText.oneLine) ?? CardText.kind(kind)
        if phase == .notPaired { act = .init(lines: [CardText.notPairedAct]) }

        if let review {
            fill(review, relay, s, phase, w)
        }
        if let raw = Self.rawText(review, phase) {
            hasDetails = true
            if s.choices.showDetails { reason = .init("Reason", raw, detail: true) }
        }
        if let text = Self.relayText(phase) {
            hasDetails = true
            if s.choices.showDetails { claims.append(.init("Reason", text, detail: true)) }
        }
        footer = makeFooter(review, relay, s, phase, w)
    }

    /// The phase that may show. A review that is refused, over, or empty never gets the buttons of
    /// a good one, whatever the caller says.
    private static func shown(_ v: Review?, _ s: CardState) -> RequestPhase {
        switch s.phase {
        case .notReady, .ready, .waitingForOwner, .signFailed, .pin, .noYubiKey:
            guard let v else { return .loading }
            if v.refusal != nil { return .refused }
            if case .finished = v.status { return .timeUp(gaveUp: false) }
            if v.facts == nil { return .refused }
            return s.phase
        case .refused, .changed: return v == nil ? .loading : s.phase
        default: return s.phase
        }
    }

    private static func rawText(_ v: Review?, _ p: RequestPhase) -> String? {
        if case .signFailed(let t) = p { return CardText.raw(t) }
        return v?.refusal?.technical
    }

    /// A text of the relay that this version does not know. It is a claim like any other.
    private static func relayText(_ p: RequestPhase) -> Claim? {
        switch p {
        case .loadFailed(.other(let text)), .loadFailed(.updaterBroken(let text)): return Claim(text)
        case .ended(.other(let text)): return text
        default: return nil
        }
    }

    // MARK: Content

    private mutating func fill(_ v: Review, _ relay: String, _ s: CardState, _ phase: RequestPhase, _ w: DeviceWords) {
        let details = s.choices.showDetails
        let asks = phase.isOpen
        let clock = { (d: Date) in CardText.clock(d, locale: s.locale, timeZone: s.timeZone) }
        if let lines = CardText.act(v, picked: s.choices.time) {
            act = .init(lines: lines, subject: Self.subject(v, opened: s.choices.subjectOpened))
        }

        func item(_ n: Notice, until: String = "") -> NoticeItem {
            let t = CardText.notice(n, relay: relay, kind: v.kind, until: until, w)
            var i = NoticeItem(level: n.level, fact: t.fact, sentence: t.sentence)
            if case .unusualUser = n { (i.mono, i.advice) = (true, "If you did not expect this name, deny.") }
            // Before the YubiKey is unlocked there is nothing to approve, so there is no switch.
            if let d = n.danger, !phase.isOver, !phase.needsYubiKey {
                i.toggle = .init(danger: d, text: CardText.danger(d), isOn: s.choices.switches.contains(d), isEnabled: asks)
            }
            return i
        }
        let all = Notice.all(v, picked: s.choices.time, notSigned: s.notSigned, deniedMinutesAgo: s.deniedMinutesAgo)
        level = all.map(\.level).max() ?? .routine
        notices = all.filter { if case .longAccess = $0 { return false } else { return true } }.map { item($0) }

        // After the end there is nothing to pick, and the result says until when.
        if case .access? = v.facts, v.refusal == nil, !phase.isOver {
            let picked = v.time(picked: s.choices.time)
            for d in v.durations {
                times.append(.init(seconds: d, text: CardText.time(d), spoken: CardText.spokenTime(d), isPicked: d == picked, isEnabled: asks))
                let until = clock(s.now.addingTimeInterval(TimeInterval(d)))
                let long = Danger.access(d) != nil
                grants.append(.init(seconds: d, isShown: d == picked, act: CardText.act(v, picked: d) ?? [],
                                    rows: long ? [] : Self.grantRows(until: until, relay: relay),
                                    notice: long ? item(.longAccess(d), until: until) : nil))
            }
            // The same for every time, so it stands under all of them.
            sessionsLine = CardText.sessionsLine
        }
        let named = notices.map(\.fact) + grants.filter(\.isShown).compactMap(\.notice?.fact)
        pinnedLine = named.count > 1 ? CardText.warnings(named.count) : named.first

        // A commit has the title "What you sign" over its rows, and nobody signs this one. The rows of an
        // SSH access follow the time, and this one does not.
        if v.kind != .login { from = Self.fromRow(v, details: details) }
        let rows = Self.rows(v, s, details: details)
        checked = rows.filter { details || !$0.detail }
        if case .git(let f)? = v.facts {
            message = Self.message(f)
            if case .files(let l) = f.files { files = l }
        }
        if case .login(let f)? = v.facts, f.host == .unknown, v.refusal == nil { trustLink = CardText.trustLink }
        claims = v.claims.rows(v.kind, showHost: Self.showsClaimedHost(v), details: details)

        let more = Self.rows(v, s, details: true)
        hasDetails = Self.rows(v, s, details: false).filter { !$0.detail } != more
            || v.claims.rows(v.kind, showHost: false, details: false) != v.claims.rows(v.kind, showHost: false, details: true)
            || message.count > Self.foldedLines || files?.isEmpty == false || act?.subject?.text.isCut == true
            || more.contains { $0.value.isCut } || claims.contains { $0.cut.isCut }
    }

    private static func subject(_ v: Review, opened: Bool) -> Subject? {
        guard case .git(let f)? = v.facts else { return nil }
        if f.tag == nil, f.subject.isEmpty { return .init(text: CutText("No message"), isMissing: true, opened: false) }
        return .init(text: CutText(f.tag?.name ?? f.subject, max: CutText.subjectMax), isMissing: false, opened: opened)
    }

    /// The act of a tag shows its name, so its message keeps the first line.
    private static func message(_ f: GitFacts) -> [String] {
        guard f.tag != nil, !f.subject.isEmpty else { return f.body }
        return [f.subject] + (f.body.isEmpty ? [] : [""] + f.body)
    }

    /// The device checked the signature of the relay over all of this.
    static func fromRow(_ v: Review, details: Bool) -> CheckedRow? {
        v.origin.map { .init("From", $0.text, details ? "Signed with the key of \($0.relay)" : nil) }
    }

    private static func grantRows(until: String, relay: String) -> [CheckedRow] {
        [.init("New logins", "Until about \(until)"),
         .init("Where", "All servers set up for \(relay)")]
    }

    /// The host in the command says something only when this device does not already show it.
    private static func showsClaimedHost(_ v: Review) -> Bool {
        guard case .login(let f)? = v.facts, let named = v.claims.host else { return false }
        if case .trusted(let name) = f.host { return !HostName.same(name, named.text) }
        return true
    }

    private static func rows(_ v: Review, _ s: CardState, details: Bool) -> [CheckedRow] {
        let from = v.kind == .login ? [fromRow(v, details: details)].compactMap { $0 } : []
        switch v.facts {
        case .login(let f)?: return from + loginRows(f, v, s, details: details)
        case .git(let f)?: return gitRows(f)
        case .access(let f)?:
            return [.init("For key", f.fingerprint, mono: true, detail: true), .init("Access name", f.principal, detail: true)]
        case nil: return from
        }
    }

    private static func loginRows(_ f: LoginFacts, _ v: Review, _ s: CardState, details: Bool) -> [CheckedRow] {
        var out: [CheckedRow] = []
        switch f.host {
        case .trusted(let name):
            var second = "Matches the key you trust"
            if s.trustedNow {
                second = "You trusted this key now"
            } else if !f.namesHostKey {
                // Never "matches": the client named the key, and the signed login does not.
                second = "You trust this key, but this login does not name it"
            } else if showsClaimedHost(v) {
                second = "You trust this key as \(name)"
            } else if details, let d = f.pin?.trusted {
                second = "Matches the key you named \(name) on \(CardText.date(d, locale: s.locale, timeZone: s.timeZone))"
            }
            out.append(.init("Host", name, second))
            out.append(.init("Host key", f.fingerprint, mono: true, detail: true))
        case .unknown:
            out.append(.init("Host key", f.fingerprint, mono: true))
        case .differentKey(let name, let trusted):
            out.append(.init("Key in this login", f.fingerprint, mono: true))
            out += trusted.map { .init("Key you trust for \(name)", $0, mono: true) }
        }
        if !f.knownAs.isEmpty {
            out.append(knownHostsRow(f.knownAs))
        }
        out.append(.init("User", f.account, detail: true))
        if !f.namesHostKey, f.pin?.namedHostKey != true {
            out.append(.init("Host check", "Basic", "This server does not name its key in the login. Agent Sign checked the server’s own proof.", detail: true))
        }
        if f.isCertificate {
            out.append(.init("Certificate", "The server sent one. Agent Sign checked the key in it, not who signed it.", detail: true))
        }
        out.append(.init("Service", f.service, detail: true))
        return out
    }

    static func knownHostsRow(_ names: [String]) -> CheckedRow {
        .init("This Mac", "known_hosts has this key as \(names.prefix(4).joined(separator: ", "))")
    }

    private static func gitRows(_ f: GitFacts) -> [CheckedRow] {
        var out: [CheckedRow] = []
        if let t = f.tag { out.append(.init("Points to", t.object, mono: true)) }
        if f.tag == nil, let why = CardText.noFiles(f.files) { out.append(.init("Changes", why)) }
        if let who = f.author { out.append(.init(f.tag == nil ? "Author" : "Tagger", who)) }
        if f.tag == nil {
            // The notice has room for a short name only. The whole name must be here to open.
            if let c = f.committer { out.append(.init("Committer", c, detail: f.otherCommitter.map { CardText.short($0) == $0 } ?? true)) }
            switch f.parents {
            case 0: out.append(.init("Parent", "First commit"))
            // One parent is normal, so it stands with the details.
            case 1: out.append(.init("Parent", f.parentIDs[0], mono: true, detail: true))
            default:
                out.append(.init("Parent", "\(f.parents) parents, compared with the first"))
                // A commit can name very many.
                out += f.parentIDs.prefix(8).enumerated().map { .init("Parent \($0 + 1)", $1, mono: true, detail: true) }
                if f.parents > 8 { out.append(.init("More", "\(f.parents - 8) more parents", detail: true)) }
            }
        }
        if let tree = f.tree { out.append(.init("Tree", tree, mono: true, detail: true)) }
        out.append(.init("Signed hash", f.signedHash, mono: true, detail: true))
        return out
    }

    // MARK: Footer

    private func makeFooter(_ v: Review?, _ relay: String, _ s: CardState, _ phase: RequestPhase, _ w: DeviceWords) -> Footer {
        var f = Footer()
        let until = s.accessUntil.map { CardText.clock($0, locale: s.locale, timeZone: s.timeZone) }
        if var words = CardText.result(phase, v, relay: relay, timeLeft: s.timeLeft, until: until, signedID: s.signedID, w) {
            if phase == .pin(.first), v?.signsAfterPIN(deniedMinutesAgo: s.deniedMinutesAgo) != true { words.sentence = CardText.asksAfterPIN }
            // Only an approval draws the mark in place of a symbol.
            let symbol = phase == .approved ? nil : CardText.resultSymbol(phase, w) ?? CardText.symbol(words.tone)
            f.result = .init(symbol: symbol, words: words)
        }
        if phase.showsTime {
            f.time = CardText.timeLeft(s.timeLeft)
            f.spokenTime = CardText.spokenTimeLeft(s.timeLeft)
            f.isShort = s.timeLeft <= 15
            f.right = right(v, relay, s, phase)
        }
        f.buttons = buttons(v, s, phase, w)
        if s.holds {
            for i in f.buttons.indices where ![.close, .cancel, .checkAgain].contains(f.buttons[i].action) { f.buttons[i].isReady = false }
        }
        addEnd(&f, v, s, phase, w)
        if w.isMac { addKeys(&f, s, phase) }
        return f
    }

    /// True when the subject or the tag name is cut, and nobody opened it.
    private func subjectUnread(_ s: CardState) -> Bool { act?.subject?.text.isCut == true && !s.choices.subjectOpened }

    /// The row of a name in a commit or a tag that is cut, and that nobody opened.
    private func unreadName(_ v: Review?) -> String? {
        guard v?.kind == .commit || v?.kind == .tag else { return nil }
        return checked.first { ["Author", "Tagger", "Committer"].contains($0.label) && $0.value.isCut && !isOpen(.checked($0.label)) }?.label
    }

    /// The switches that show now.
    var toggles: [Switch] { (notices + grants.filter(\.isShown).compactMap(\.notice)).compactMap(\.toggle) }

    private func right(_ v: Review?, _ relay: String, _ s: CardState, _ phase: RequestPhase) -> String? {
        if s.typing { return CardText.stopTyping }
        if phase == .ready || phase == .notReady {
            if !s.choices.warningsSeen {
                if pinnedLine != nil { return CardText.readWarning }
                if !times.isEmpty { return CardText.scrollToSeeAll }
            }
            if subjectUnread(s) { return v?.kind == .tag ? CardText.readTagName : CardText.readSubject }
            if let label = unreadName(v) { return CardText.readName(label) }
        }
        if s.waiting > 0 { return CardText.moreWaiting(s.waiting) }
        return s.requestNumber >= RequestCount.many ? CardText.manyRequests(s.requestNumber, relay: relay) : nil
    }

    private func buttons(_ v: Review?, _ s: CardState, _ phase: RequestPhase, _ w: DeviceWords) -> [Button] {
        let deny = Button(.deny, "Deny")
        let close = Button(.close, "Close"), open = Button(.openApp, "Open Agent Sign")
        switch phase {
        case .notReady, .ready:
            // One check for every rule: all switches, the whole subject, the notices, and time.
            let ready = phase == .ready && s.timeLeft > 0 && !subjectUnread(s) && unreadName(v) == nil
                && (s.choices.warningsSeen || (pinnedLine == nil && times.isEmpty))
                && toggles.allSatisfy(\.isOn)
            let kind = v?.kind ?? .unknown, time = v?.time(picked: s.choices.time)
            let high = level >= .high
            return [Button(.deny, "Deny", high ? .strong : .neutral, isReady: phase == .ready || !w.isMac || s.denyWorks),
                    Button(.approve, CardText.approve(kind, time: time), high ? .outline : .primary,
                           spoken: CardText.approve(kind, time: time, spoken: true), isReady: ready,
                           symbol: CardText.symbol(s.signsWith, w))]
        case .refused where v?.refusal == .anotherRequest: return [close]
        case .refused, .changed: return [deny]
        case .loading: return s.canClose ? [close] : []
        case .loadFailed: return (s.canClose ? [close] : []) + [Button(.tryAgain, "Try again")]
        case .waitingForOwner(.yubiKey): return [Button(.cancel, "Cancel")]
        case .denyNotSent: return [Button(.denyAgain, "Deny again")]
        case .signFailed(let t):
            switch t {
            // iOS has no way from an app to the page of Face ID.
            case .notSetUp where w.isMac: return [deny, Button(.openSettings, "Open System Settings")]
            case .keyDead, .keyMissing, .relayRenamed: return [deny, open]
            case .noLibrary: return [deny, Button(.copyPath, "Copy path")]
            // It signs, so it looks like Approve.
            default: return [deny, Button(.tryAgain, "Try again", .primary)]
            }
        case .notConfirmed(timeOver: false): return [close, Button(.checkAgain, "Check again")]
        case .timeUp(gaveUp: true), .expired, .ended: return [close]
        case .pin(let step):
            let signs = v?.signsAfterPIN(deniedMinutesAgo: s.deniedMinutesAgo) == true
            return step.hasField ? [deny, Button(.unlock, signs ? "Unlock and approve" : "Unlock", .primary)] : [deny]
        case .noYubiKey: return [deny]
        case .notPaired, .deviceLocked: return [open]
        case .waitingForOwner, .sending, .approved, .denied, .tooLate, .elsewhere, .timeUp, .notConfirmed: return []
        }
    }

    /// The link, and how a card ends.
    private func addEnd(_ f: inout Footer, _ v: Review?, _ s: CardState, _ phase: RequestPhase, _ w: DeviceWords) {
        switch phase {
        case .approved: f.closesAfter = v?.kind == .access ? 2.5 : 1.2
        case .denied:
            f.closesAfter = w.isMac ? 1.2 : 4
            if !w.isMac { f.link = CardText.unexpectedLink }
        case .elsewhere: f.closesAfter = 2.5
        case .expired, .ended: if w.isMac { f.closesAfter = 4 }
        case .tooLate, .notConfirmed(timeOver: true): f.link = CardText.unexpectedLink
        default: break
        }
        if s.voiceOver { f.closesAfter = nil }
        // Every end that stays needs a way out.
        if phase.isEnd, f.closesAfter == nil, f.buttons.isEmpty, s.canClose || s.voiceOver {
            f.buttons = [Button(.close, "Close")]
        }
    }

    private func addKeys(_ f: inout Footer, _ s: CardState, _ phase: RequestPhase) {
        guard s.hasKeyboard else { return }
        // What Return is for. The button can still be off.
        let enter: Button.Action?
        switch phase {
        // Return never approves a card with a switch.
        case .notReady, .ready: enter = toggles.isEmpty ? .approve : nil
        case .refused, .changed: enter = .deny
        case .pin(let step): enter = step.hasField ? .unlock : nil
        case .noYubiKey, .signFailed: enter = nil
        default: return
        }
        for i in f.buttons.indices {
            let action = f.buttons[i].action
            f.buttons[i].keys = (action == .deny ? [.esc] : []) + (action == enter ? [.enter] : [])
            if action == enter, f.buttons[i].isReady, !s.holds { f.returnKey = enter }
        }
    }
}

extension RequestPhase {
    /// The owner can still change the time and the switches.
    var isOpen: Bool { self == .notReady || self == .ready }

    /// The key cannot sign yet.
    var needsYubiKey: Bool {
        switch self {
        case .pin, .noYubiKey: return true
        default: return false
        }
    }

    /// The request is over, or nobody here can answer it any more. The switches are gone.
    var isOver: Bool {
        switch self {
        case .timeUp, .refused, .changed, .notConfirmed, .denyNotSent: return true
        default: return isEnd
        }
    }

    /// On the Mac the card becomes a small panel after Approve: the header, the act on one line,
    /// and how it goes.
    public var usesSmallPanel: Bool {
        switch self {
        case .waitingForOwner, .sending(.approve), .approved, .elsewhere, .timeUp, .expired, .ended, .signFailed(.noTouch),
             .notConfirmed: return true
        default: return false
        }
    }

    /// The time line stands over the buttons. In other phases the result line has the time, or
    /// there is none.
    var showsTime: Bool {
        switch self {
        case .notReady, .ready, .refused, .changed, .pin, .noYubiKey: return true
        default: return false
        }
    }
}
