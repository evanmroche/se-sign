import Foundation

/// The words for this device: "iPhone" or "Mac", and "Face ID" or "Touch ID".
public struct DeviceWords: Equatable, Sendable {
    public enum Device: String, Sendable { case iPhone, mac = "Mac" }
    public enum Biometry: String, Sendable { case faceID = "Face ID", touchID = "Touch ID" }

    public var device: Device
    public var biometry: Biometry

    public init(_ device: Device, _ biometry: Biometry) {
        self.device = device
        self.biometry = biometry
    }

    public static let iPhone = DeviceWords(.iPhone, .faceID)
    public static let mac = DeviceWords(.mac, .touchID)

    var name: String { device.rawValue }
    var bio: String { biometry.rawValue }
    var isMac: Bool { device == .mac }
    /// The name of the app on this device.
    var app: String { isMac ? "Agent Sign Desk" : "Agent Sign" }
}

/// How a text looks. A mark and a word always say the same.
public enum Tone: String, Codable, Sendable { case plain, ok, gray, notice, danger, busy }

/// A bold line, and at most one gray sentence.
public struct Words: Equatable, Sendable {
    public var tone: Tone
    public var fact: String
    public var sentence: String?
    /// A command that the owner types. It gets its own line with a copy button.
    public var command: String?

    public init(_ tone: Tone, _ fact: String, _ sentence: String? = nil, command: String? = nil) {
        self.tone = tone
        self.fact = fact
        self.sentence = sentence
        self.command = command
    }
}

/// Why a call to a relay did not work.
public enum RelayTrouble: Equatable, Sendable {
    /// Seconds until this device stopped waiting, when it is known.
    case noAnswer(after: Int?)
    case offline
    case notReached
    case localNetworkBlocked
    /// iOS gives one error for "offline" and "local network blocked".
    case maybeLocalNetwork
    case behindProxy
    case wrongSigner
    case tooLarge
    /// The address on this Mac answers with another key.
    case wrongLocalAddress
    case unpaired
    case clock
    case relayIsNewer
    case relayIsOlder
    case addressNotAllowed
    case requestGone
    case cannotSave
    case notConfirmed
    case otherKeyList
    case keyHeld(String)
    /// The relay removed this device, but could not write that down yet.
    case removedNotSaved
    case updatedByAnotherMac
    /// The raw text, for the details.
    case updaterBroken(String)
    case other(String)

    /// Reads the error of a call. The relay's own texts are matched whole, or by a fixed start.
    public init(_ e: RelayError, relay: String) {
        let text = e.description
        if e.unreachable {
            switch e.network {
            case .timedOut?: self = .noAnswer(after: e.waited)
            #if os(iOS)
            case .notConnectedToInternet?: self = .maybeLocalNetwork
            #else
            case .notConnectedToInternet?: self = .offline
            #endif
            default: self = .notReached
            }
            return
        }
        if text.hasPrefix("\(relay) answered with more than ") { self = .tooLarge; return }
        if e.unsigned { self = (500...599).contains(e.status ?? 0) ? .behindProxy : .wrongSigner; return }
        switch text {
        case "unauthorized": self = .unpaired
        case "unauthorized: the clocks of this device and the relay differ by more than 2 minutes": self = .clock
        case "\(relay) is newer than this app. Update Agent Sign on this device": self = .relayIsNewer
        case "source address not allowed": self = .addressNotAllowed
        case "not found": self = .requestGone
        case "the relay blocks this device now, but could not save that": self = .removedNotSaved
        case "Agent Sign Desk on this Mac updates this relay": self = .updatedByAnotherMac
        case "\(relay) did not confirm the call": self = .notConfirmed
        case "\(relay) answered with another key set": self = .otherKeyList
        case "\(relay) did not prove its key there": self = .wrongLocalAddress
        default:
            if text.hasPrefix("cannot save ") {
                self = .cannotSave
            } else if text.hasPrefix("the relay cannot read the state of the updater") || text == "the relay could not start the updater" {
                self = .updaterBroken(ShownText.oneLine(text))
            } else if let name = Self.heldKey(text) {
                self = .keyHeld(name)
            } else {
                self = .other(ShownText.oneLine(text))
            }
        }
    }

    /// "key name <x> is held by another device".
    private static func heldKey(_ text: String) -> String? {
        let end = " is held by another device"
        guard text.hasSuffix(end) else { return nil }
        for start in ["key name ", "key "] where text.hasPrefix(start) {
            let name = String(text.dropFirst(start.count).dropLast(end.count))
            if KeyNames.isValidRelayName(name) { return name }
        }
        return nil
    }
}

/// Why this device did not make a signature, or why the relay did not take it.
public enum SignTrouble: Equatable, Sendable {
    case lockout
    case notSetUp
    case keyDead
    case keyMissing(String)
    /// The Mac is locked, or its lid is closed.
    case macUnavailable
    case noTouch
    case agentUnreachable
    /// The ssh-agent answered with something else. The raw text.
    case agentFailed(String)
    case noLibrary(path: String)
    case notAccepted
    case relayRenamed(to: String)
    case clockAhead
    case other(String)

    /// The signed errors of a relay for an answer. Nil: it is no error about the signature.
    public init?(_ e: RelayError) {
        guard !e.unreachable, !e.unsigned else { return nil }
        let renamed = "bad certificate: the relay was renamed from ", end = ". Pair this device again"
        switch e.description {
        case "bad signature", "bad certificate": self = .notAccepted
        case "bad certificate: the clock of this device is ahead of the relay's clock": self = .clockAhead
        case let t where t.hasPrefix(renamed) && t.hasSuffix(end):
            let names = t.dropFirst(renamed.count).dropLast(end.count).components(separatedBy: " to ")
            guard names.count == 2, KeyNames.isValidRelayName(names[1]) else { self = .notAccepted; return }
            self = .relayRenamed(to: names[1])
        default: return nil
        }
    }
}

/// One step of the YubiKey PIN on the Mac.
public enum PINStep: Equatable, Sendable {
    case first
    /// The YubiKey did not sign, and can have forgotten its PIN.
    case reload
    /// One try is left.
    case wrong
    /// These did not cost a try.
    case notAPIN, stillRunning, agentUnreachable
    case noLibrary(path: String)
    /// Agent Sign takes no more PINs.
    case blocked

    /// True when the card has the PIN field.
    public var hasField: Bool {
        switch self {
        case .first, .reload, .wrong, .notAPIN: return true
        case .stillRunning, .agentUnreachable, .noLibrary, .blocked: return false
        }
    }
}

/// Why the relay ended a request with no answer.
public enum EndReason: Equatable, Sendable {
    case keyRemoved, deviceRemoved, pairingChanged, clientLeft, relayStopped
    /// The relay does not know the request any more.
    case gone
    /// The relay's own text, which this version does not know.
    case other(Claim?)
    /// The card had an invented request.
    case sample
}

/// Every text of the approval card, the banners and the history. Nothing here reads the clock, the
/// store or the network. Text of a request comes in only as `RequestFacts` or a cleaned name.
public enum CardText {
    // MARK: Names and small parts

    public static func kind(_ k: RequestKind) -> String {
        switch k {
        case .login: return "SSH login"
        case .commit: return "Git commit"
        case .tag: return "Git tag"
        case .access: return "SSH access"
        case .unknown: return "Request"
        }
    }

    /// The SF Symbol of a kind.
    public static func symbol(_ k: RequestKind) -> String {
        switch k {
        case .login: return "terminal"
        case .commit: return "signature"
        case .tag: return "tag"
        case .access: return "key.radiowaves.forward"
        case .unknown: return "questionmark.circle"
        }
    }

    public static func symbol(_ t: Tone) -> String? {
        switch t {
        case .ok: return "checkmark.circle.fill"
        case .gray: return "minus.circle"
        case .notice: return "exclamationmark.triangle.fill"
        case .danger: return "exclamationmark.octagon.fill"
        case .plain, .busy: return nil
        }
    }

    /// The word in "Face ID signs this ...".
    private static func noun(_ k: RequestKind) -> String {
        switch k {
        case .login: return "login"
        case .commit: return "commit"
        case .tag: return "tag"
        case .access: return "SSH access"
        case .unknown: return "request"
        }
    }

    /// "15 min", "1 h".
    public static func time(_ seconds: Int) -> String {
        seconds < 3600 ? "\(seconds / 60) min" : "\(seconds / 3600) h"
    }

    /// "15 minutes", "1 hour", for VoiceOver.
    public static func spokenTime(_ seconds: Int) -> String {
        let (n, unit) = seconds < 3600 ? (seconds / 60, "minute") : (seconds / 3600, "hour")
        return "\(n) \(unit)\(n == 1 ? "" : "s")"
    }

    public static func timeLeft(_ seconds: Int) -> String { "\(max(0, seconds)) s left" }
    public static func spokenTimeLeft(_ seconds: Int) -> String { "\(max(0, seconds)) second\(seconds == 1 ? "" : "s") left" }
    /// Said once.
    public static let fifteenSeconds = "15 seconds left"

    /// The clock time in the device's own format.
    public static func clock(_ d: Date, locale: Locale, timeZone: TimeZone) -> String {
        format(d, locale, timeZone) { $0.dateStyle = .none; $0.timeStyle = .short }
    }

    /// The same with the seconds.
    static func exactClock(_ d: Date, locale: Locale, timeZone: TimeZone) -> String {
        format(d, locale, timeZone) { $0.dateStyle = .none; $0.timeStyle = .medium }
    }

    /// "12 Jan 2027".
    public static func date(_ d: Date, locale: Locale, timeZone: TimeZone) -> String {
        format(d, locale, timeZone) { $0.dateStyle = .medium; $0.timeStyle = .none }
    }

    private static func format(_ d: Date, _ locale: Locale, _ zone: TimeZone, _ set: (DateFormatter) -> Void) -> String {
        let f = DateFormatter()
        f.locale = locale
        f.timeZone = zone
        set(f)
        return f.string(from: d)
    }

    /// "4th", "11th", "22nd".
    static func ordinal(_ n: Int) -> String {
        if (11...13).contains(n % 100) { return "\(n)th" }
        switch n % 10 {
        case 1: return "\(n)st"
        case 2: return "\(n)nd"
        case 3: return "\(n)rd"
        default: return "\(n)th"
        }
    }

    public static func moreWaiting(_ n: Int) -> String { "\(n) more waiting" }
    public static func manyRequests(_ n: Int, relay: String) -> String { "\(ordinal(n)) request from \(relay) in 5 min" }
    public static let readWarning = "Read the warning first"
    public static let readSubject = "Read the subject first"
    public static let readTagName = "Read the tag name first"
    public static let showDetails = "Show details"
    public static let hideDetails = "Hide details"
    public static let trustLink = "Trust this key…"
    public static let unexpectedLink = "Did not expect this?"
    public static func moreCharacters(_ n: Int) -> String { "+\(n) character\(n == 1 ? "" : "s"). Show all" }
    public static func moreLines(_ n: Int) -> String { "+\(n) line\(n == 1 ? "" : "s"). Show all" }
    public static func warnings(_ n: Int) -> String { "\(n) warnings" }
    /// Under the card in the app, for the first times.
    public static let closingDoesNotDeny = "Closing does not deny. Find it again on the home screen."

    /// The name of another device, which the relay gives. Always after our own words.
    static func device(_ name: String) -> String { HostName.inSentence(name) ?? "another device" }

    // MARK: The act

    /// The lines of the act. The subject or the tag name of a git request is not in it. Nil when
    /// this device could not read what is asked.
    public static func act(_ v: Review, picked: Int? = nil) -> [String]? {
        switch v.facts {
        case .login(let f)?:
            let plain = HostName.isPlainUser(f.account)
            let user = plain ? "as \(f.account)" : "with an unusual user name"
            switch f.host {
            case .trusted(let name): return ["Log in to \(name)", user]
            case .unknown: return ["Log in to an unknown host", user]
            case .differentKey:
                let host = "Log in to a host with a different key"
                return plain ? ["\(host) \(user)"] : [host, user]
            }
        case .git(let f)?: return [f.tag == nil ? "Sign this commit" : "Sign this tag"]
        case .access?:
            guard let s = v.time(picked: picked) else { return ["Let \(v.relayName) log in", "to your servers"] }
            return ["Let \(v.relayName) log in", "to your servers for \(time(s))"]
        case nil: return v.kind == .login ? ["Log in to a server"] : nil
        }
    }

    /// The act on one line, the same in the banner, the lists, the menu and the window title. The
    /// host comes first, so a line that the system cuts keeps it.
    public static func oneLine(_ v: Review) -> String {
        switch v.facts {
        case .git(let f)?:
            if let t = f.tag { return "Sign tag \(quoted(t.name))" }
            return f.subject.isEmpty ? "Sign commit with no message" : "Sign commit \(quoted(f.subject))"
        case .access?: return "Let \(v.relayName) log in to your servers"
        default: return act(v)?.joined(separator: " ") ?? kind(v.kind)
        }
    }

    static func quoted(_ s: String) -> String { "“\(CutText(s, max: CutText.subjectMax).shown)”" }

    public static func windowTitle(_ v: Review) -> String { "Approval: \(oneLine(v))" }
    public static func newRequest(_ v: Review) -> String { "New request: \(oneLine(v))" }

    /// The reason in the Touch ID prompt. Never the subject: the agent chose that text.
    public static func promptReason(_ v: Review, picked: Int?) -> String {
        switch v.facts {
        case .login(let f)?:
            switch f.host {
            case .trusted(let name): return "approve an SSH login to \(name)"
            case .unknown: return "approve an SSH login to an unknown host"
            case .differentKey: return "approve an SSH login to a host with a different key"
            }
        case .git(let f)?: return f.tag == nil ? "sign a commit" : "sign a tag"
        case .access?: return "give SSH access" + (v.time(picked: picked).map { " for \(time($0))" } ?? "")
        case nil: return "approve a request"
        }
    }

    public static func approve(_ k: RequestKind, time s: Int?, spoken: Bool = false) -> String {
        switch k {
        case .login: return "Approve login"
        case .commit: return "Approve commit"
        case .tag: return "Approve tag"
        case .access: return s.map { "Approve for \(spoken ? spokenTime($0) : time($0))" } ?? "Approve"
        case .unknown: return "Approve"
        }
    }

    // MARK: Groups

    public static func checkedTitle(_ k: RequestKind, _ w: DeviceWords) -> String {
        switch k {
        case .commit, .tag: return "What you sign"
        case .access: return "Set by this \(w.name)"
        case .login, .unknown: return "Checked on this \(w.name)"
        }
    }

    /// Over what only the relay reports.
    public static let claimsTitle = "Reported details"
    /// Before each of its rows, for VoiceOver.
    public static let spokenClaim = "Reported:"

    public static func filesChanged(_ n: Int) -> String { n == 0 ? "No file changed" : "\(n) file\(n == 1 ? "" : "s") changed" }
    public static func moreFiles(_ n: Int) -> String { "+\(n) file\(n == 1 ? "" : "s"). Show all" }

    /// In place of the files, when this device has no checked list.
    static func noFiles(_ f: FileList) -> String? {
        switch f {
        case .files: return nil
        case .none(.tooMany): return "Not shown: too many changes"
        case .none, .mismatch: return "Not shown"
        }
    }

    // MARK: Notices

    /// The words of a notice. `until`: when new logins stop, for a long access.
    public static func notice(_ n: Notice, relay: String, kind k: RequestKind, until: String = "", _ w: DeviceWords) -> Words {
        let tone: Tone = n.level >= .high ? .danger : .notice
        func say(_ fact: String, _ sentence: String?) -> Words { Words(tone, fact, sentence) }
        switch n {
        case .refused(let why): return refusal(why, relay: relay, w)
        case .unknownHost:
            return say("Unknown host key", "You have not trusted this key before. If you did not expect a new host, deny.")
        case .differentKey(let name):
            return say("Not the key you trust for \(name)",
                       "The server can have a new key, or it is another machine. Check the server first.")
        case .forwardedAgent:
            return say("Through a forwarded agent", "Another machine on the path may have asked for this.")
        case .release:
            return say("This commit can update every part of Agent Sign",
                       "Relays and Macs that follow this repo can install it by themselves. A Mac can then put it on your iPhone too.")
        case .longAccess:
            return say("You cannot stop this from here", "New logins until about \(until), on all servers set up for \(relay).")
        case .notSigned(let why):
            let r = signing(why, relay: relay, w)
            return say("Not signed yet", [r.fact, r.sentence].compactMap { $0 }.map(sentence).joined(separator: " "))
        case .deniedBefore(let m):
            let same: String
            switch k {
            case .login: same = "Same user and host, from \(relay)."
            case .commit: same = "Same commit, from \(relay)."
            case .tag: same = "Same tag, from \(relay)."
            case .access, .unknown: same = "From \(relay)."
            }
            return say("You denied a request like this \(m) min ago", same)
        case .hostKeyNotNamed(let host):
            return say("This login does not name the host key",
                       "Earlier logins to \(host) did. If nothing changed on the server, deny.")
        case .unusualUser(let name): return say("Unusual user name", name)
        case .extraText(let text, let user):
            let shown = HostName.inSentence(String(text.dropFirst())).map { ":\($0). " } ?? ""
            return say("Extra text after the user name", "\(shown)Most servers ignore it\(HostName.isPlainUser(user) ? " and log in as \(user)" : "").")
        case .service(let x):
            return say("Unusual SSH service" + (HostName.inSentence(x).map { ": \($0)" } ?? ""), "A normal login uses ssh-connection.")
        case .field("", let count):
            return say(count == 1 ? "A commit field with an odd name" : "\(count) commit fields with odd names",
                       "Agent Sign does not know \(count == 1 ? "this field. It" : "them. They") will be signed too.")
        case .field(let name, let count):
            return say("Unusual commit field: \(name)" + (count > 1 ? ", \(count) times" : ""),
                       name == "mergetag" ? "This commit merges a signed tag. Read it if you did not expect a merge."
                           : "Agent Sign does not know this field. It will be signed too.")
        case .moreFields(let count):
            return say(count == 1 ? "1 more unusual field" : "\(count) more unusual fields",
                       "Agent Sign does not know them. They will be signed too.")
        case .otherCommitter(let a, let c):
            // Both are the agent's text. A long one has its whole text in a row.
            return say("Another person committed this", "Author “\(short(a))”, committer “\(short(c))”.")
        case .tagOf(let type):
            let known = ["blob": "a file", "tree": "a folder", "tag": "another tag"][type] ?? "something else"
            return say("This tag points to \(known), not to a commit", "Check that you expect this.")
        case .longSubject(let count): return say("Long subject: \(count) characters", readAll)
        case .longTagName(let count): return say("Long tag name: \(count) characters", readAll)
        case .blankSubject: return say("The subject looks empty", "The first line has only special spaces.")
        case .strayMarks(let count):
            return say("Hidden characters in the message",
                       count == 1 ? "1 mark that you cannot see. It shows as � here." : "\(count) marks that you cannot see. They show as � here.")
        case .filesDoNotMatch: return say("The file list does not match this commit", "\(relay) sent it with the request. Agent Sign shows none of it.")
        case .opensMore(let all):
            return say("This login opens more than a command", all.map(opens).joined(separator: " "))
        case .knownHostsNotRead(let file):
            return say("Agent Sign cannot read \(file)", "This key can be marked as revoked there. Check it on the server first.")
        case .remoteNotShown: return say("The repo address is not shown", "It is too long or has hidden characters.")
        }
    }

    private static func opens(_ o: SSHCommandLine.Opening) -> String {
        switch o {
        case .localTunnel: return "A tunnel into the server’s network."
        case .remoteTunnel: return "A tunnel from the server back to the relay."
        case .proxy: return "A proxy that sends other traffic through the server."
        case .sharedConnection: return "A connection that can stay open. More commands can use it, and you are not asked again."
        }
    }

    private static let readAll = "Open “Show all” and read it before you approve."
    static func short(_ who: String) -> String { CutText(who, max: CutText.subjectMax).shown }

    /// The text with a full stop.
    private static func sentence(_ s: String) -> String { s.hasSuffix(".") || s.hasSuffix(":") ? s : s + "." }

    /// The switch at the end of a danger.
    public static func danger(_ d: Danger) -> String {
        switch d {
        case .unknownHost: return "I expect a new host"
        case .differentKey: return "I expect a different key"
        case .forwardedAgent: return "I expect a forwarded agent"
        case .release: return "I expect a release"
        case .access4h: return "I want 4 hours of access"
        case .access8h: return "I want 8 hours of access"
        }
    }

    // MARK: Refusals

    /// The short reason, after "Refused: ", and its sentence.
    static func reason(_ why: Refusal, relay: String, _ w: DeviceWords) -> (short: String, sentence: String?) {
        switch why {
        case .payloadMismatch:
            return ("the message does not match", "The text sent for you to read is not what would be signed.")
        case .noPayload: return ("there is no message to check", "On \(relay), sign with agent-sign-git.")
        case .notGitObject, .notSignature:
            return ("this is not a git commit or tag", "Agent Sign cannot show you what you would sign.")
        case .namespace(let x): return ("this is not for git", "It asks for a signature for \(HostName.inSentence(x) ?? "something else").")
        case .hash: return ("an old kind of signature", "Update agent-sign on \(relay).")
        case .revoked(let file):
            return ("this \(w.name) marks the host key as revoked",
                    "A line in \(file) says that this key must not be used. ssh refuses it too.")
        case .hiddenCharacters: return ("the message has hidden control characters", "They can hide what the text says.")
        case .unknownKey:
            return ("this key is not on this \(w.name)", "It was deleted or replaced. Open \(w.app) to send the key list again.")
        case .notLogin, .badBase64, .notPublicKey, .badID, .other("Unknown request"):
            return ("the request is damaged", "Agent Sign cannot read it.")
        case .loginNamesAnotherKey, .loginNamesAnotherHost, .hostSignature, .anotherSession:
            return ("the server’s identity does not check out", "The proof that the server sent does not fit this login.")
        case .noHostBinding:
            return ("the login does not say which server it is for", "Update OpenSSH on \(relay) to 8.9 or later.")
        case .userName, .noUser: return ("the user name is not usable", "It is empty, too long, or has hidden characters.")
        case .hostKeyType: return ("unknown kind of host key", "Agent Sign cannot check this server.")
        case .certKeyType: return ("this kind of key gets no access", "Agent Sign gives access to ed25519 and P-256 keys only.")
        case .anotherRelay: return ("it names another relay", "The answer does not come from the relay you paired.")
        case .renamed(let x): return ("the relay has a new name", "It now \(HostName.inSentence(x).map { "calls itself \($0)" } ?? "has another name"). Remove it and pair it again.")
        case .changed: return ("the request changed", "\(relay) sent other content while this was open. Do not trust it.")
        case .anotherRequest: return ("this is another request", "\(relay) did not send the request that you opened.")
        case .other(let text): return (ShownText.oneLine(text), nil)
        }
    }

    public static func refusal(_ why: Refusal, relay: String, _ w: DeviceWords) -> Words {
        let r = reason(why, relay: relay, w)
        return Words(.danger, "Refused: \(r.short)", r.sentence)
    }

    // MARK: Relay calls

    public static func trouble(_ t: RelayTrouble, relay: String, _ w: DeviceWords) -> Words {
        switch t {
        case .noAnswer(let s): return Words(.notice, s.map { "No answer in \($0) seconds." } ?? "No answer in time.")
        case .offline: return Words(.notice, "This \(w.name) is offline.")
        case .notReached: return Words(.notice, "The address did not answer. Is Tailscale or the VPN on?")
        case .localNetworkBlocked: return Words(.notice, "iOS blocks the local network for Agent Sign.")
        case .maybeLocalNetwork:
            return Words(.notice, "The address did not answer. If \(relay) is on your own network, allow Local Network for Agent Sign.")
        case .behindProxy: return Words(.notice, "\(relay) is not answering behind its proxy.")
        case .wrongSigner: return Words(.danger, "The answer is not from \(relay).")
        case .tooLarge: return Words(.notice, "The answer of \(relay) is too large.")
        case .wrongLocalAddress: return Words(.danger, "The address on this Mac does not belong to \(relay).")
        case .unpaired: return Words(.danger, "\(relay) no longer knows this device. Pair it again.")
        case .clock: return Words(.notice, "The clock of this device or of \(relay) is wrong.")
        case .relayIsNewer: return Words(.notice, "\(relay) runs a newer Agent Sign. Update this \(w.isMac ? "Mac" : "app").")
        case .relayIsOlder: return Words(.notice, "\(relay) needs an update.")
        case .addressNotAllowed: return Words(.notice, "\(relay) does not allow this network address. Check allow_from.")
        case .requestGone: return Words(.gray, "This request is gone.")
        case .cannotSave: return Words(.notice, "\(relay) could not save it. Check its disk.")
        case .notConfirmed: return Words(.notice, "\(relay) did not confirm this. Try again.")
        case .otherKeyList: return Words(.notice, "\(relay) did not take the key list as this device sent it.")
        case .keyHeld(let name):
            return Words(.notice, "Another device on \(relay) has a key named \(name). Delete or rename one of them.")
        case .removedNotSaved: return Words(.notice, "Removed. \(relay) could not save it yet. Check its disk.")
        case .updatedByAnotherMac: return Words(.notice, "Agent Sign Desk on that Mac updates \(relay).")
        case .updaterBroken: return Words(.notice, "\(relay) cannot start its updater.")
        case .other: return Words(.notice, "\(relay) gave an answer that Agent Sign does not know.")
        }
    }

    /// The button for the two cases that iOS can fix.
    public static let turnOnInSettings = "Turn on in Settings"

    /// A pairing whose answer has other keys than this device sent. A proxy can have paired its
    /// own keys, so every device must go.
    public static func pairingNotConfirmed(relay: String, _ w: DeviceWords) -> Words {
        Words(.danger, "The pairing was not confirmed",
              "Something between this \(w.name) and \(relay) may have changed the keys. Run this on \(relay). It removes every device. Then pair each one again:",
              command: "sudo agent-sign unpair")
    }

    /// Under every error of a pairing: the call can have arrived.
    public static let beforePairingAgain = Words(.plain, "Before you try again, look for a device that you did not pair:",
                                                 command: "sudo agent-sign devices")

    // MARK: Signing

    public static func signing(_ t: SignTrouble, relay: String, _ w: DeviceWords) -> Words {
        switch t {
        case .lockout:
            return Words(.notice, "\(w.bio) is locked", "Lock the \(w.name) and unlock it with the passcode. Then try again.")
        case .notSetUp: return Words(.danger, "\(w.bio) is not set up", "The key needs it. Open Settings.")
        case .keyDead:
            return Words(.danger, "This key no longer works", "\(w.bio) was set up again on this \(w.name). Make a new key in Agent Sign.")
        case .keyMissing(let name): return Words(.danger, "The key \(name) is missing", "Make it again in Agent Sign.")
        case .macUnavailable: return Words(.notice, "Touch ID is not available now", "Unlock the Mac, or open its lid.")
        // The agent gives one code for "no touch", "refused" and "PIN forgotten".
        case .noTouch: return Words(.notice, "The YubiKey did not sign", "No touch came, or the YubiKey refused.")
        case .agentUnreachable:
            return Words(.danger, "Cannot reach the ssh-agent", "The YubiKey needs it. Log out and in again, or run yk-load.")
        case .agentFailed: return Words(.danger, "The ssh-agent did not answer", "Log out and in again, or run yk-load.")
        case .noLibrary(let path): return Words(.danger, "The YubiKey library is missing", path)
        case .notAccepted:
            return Words(.danger, "\(relay) did not accept the signature",
                         w.isMac ? "Compare the versions on the page Updates." : "Compare the versions in Settings, Versions.")
        case .relayRenamed(let x): return Words(.danger, "\(relay) has a new name", "It now calls itself \(x). Remove it and pair it again.")
        case .clockAhead: return Words(.notice, "The clocks differ", "This device is ahead of \(relay). Set both clocks to automatic.")
        case .other(let text): return Words(.danger, "Signing failed", CutText(ShownText.oneLine(text)).shown)
        }
    }

    /// The raw text of an error, whole, for the details.
    static func raw(_ t: SignTrouble) -> String? {
        switch t {
        case .other(let s), .agentFailed(let s): return ShownText.oneLine(s)
        default: return nil
        }
    }

    public static func pin(_ s: PINStep) -> Words {
        switch s {
        case .first: return Words(.plain, "Unlock the YubiKey", "Agent Sign loads it, then you touch it.")
        case .reload: return Words(.plain, "Unlock the YubiKey again", "The YubiKey did not sign. It can have forgotten its PIN.")
        case .wrong: return Words(.notice, "That PIN did not work", "1 try left here. The YubiKey locks after 3 wrong PINs.")
        case .notAPIN: return Words(.notice, "A YubiKey PIN has 6 to 8 characters", "This one was not tried.")
        case .stillRunning: return Words(.notice, "Another PIN try is running", "Wait for it to end.")
        case .agentUnreachable: return Words(.danger, "Cannot reach the ssh-agent", "The PIN was not tried.")
        case .noLibrary(let path): return Words(.danger, "The YubiKey library is missing", path)
        case .blocked:
            return Words(.notice, "Two PIN tries failed",
                         "Agent Sign stops here, so that the YubiKey does not lock. Load it yourself in Terminal:", command: "yk-load")
        }
    }

    /// After the first PIN of a request with a warning or a choice.
    static let asksAfterPIN = "Agent Sign loads it, then asks you again."

    public static let pinField = "YubiKey PIN"

    // MARK: Results

    static func ended(_ r: EndReason, relay: String) -> Words {
        switch r {
        case .keyRemoved: return Words(.gray, "Ended. The key was removed.")
        case .deviceRemoved: return Words(.gray, "Ended. This device was removed from \(relay).")
        case .pairingChanged: return Words(.gray, "Ended. The pairing changed.")
        case .clientLeft: return Words(.gray, "Ended. The program stopped waiting.", "Nothing was sent to it.")
        case .relayStopped: return Words(.gray, "Ended. \(relay) stopped.", "Ask the agent to try again.")
        case .gone: return Words(.gray, "This request is gone.")
        case .sample: return Words(.gray, "This was a sample. Nothing was signed.")
        case .other: return Words(.gray, "Ended.", "\(relay) gave no reason that Agent Sign knows.")
        }
    }

    /// The words after "Approved". `until`: the end time that was signed, as text.
    static func approved(_ v: Review?, relay: String, until: String?, signedID: String? = nil) -> Words {
        switch v?.facts {
        case .login(let f)?:
            switch f.host {
            case .trusted(let name): return Words(.ok, "Approved", "\(relay) can log in to \(name).")
            case .unknown: return Words(.ok, "Approved", "\(relay) can log in to an unknown host.")
            case .differentKey: return Words(.ok, "Approved", "\(relay) can log in to a host with a different key.")
            }
        case .git(let f)?:
            let id = signedID.map { "\n\(f.tag == nil ? "Commit" : "Tag") \($0.prefix(10))" } ?? ""
            return Words(.ok, "Approved", (f.tag == nil ? "The commit is signed." : "The tag is signed.") + id)
        case .access?:
            return Words(.ok, until.map { "Approved until \($0)" } ?? "Approved", "New logins until then. Open sessions can stay longer.")
        case nil: return Words(.ok, "Approved")
        }
    }

    /// The result line of a phase. Nil for a phase that shows the time and the buttons only.
    static func result(_ p: RequestPhase, _ v: Review?, relay: String, timeLeft: Int, until: String?,
                       signedID: String? = nil, _ w: DeviceWords) -> Words? {
        let left = Self.timeLeft(timeLeft)
        switch p {
        case .notReady, .ready, .refused, .changed: return nil
        case .loading: return Words(.busy, "Getting the request from \(relay)")
        case .loadFailed(let t):
            let why = trouble(t, relay: relay, w)
            return Words(why.tone == .danger ? .danger : .notice, "Cannot reach \(relay)", "\(why.fact) The request can still be open.")
        case .waitingForOwner(.biometry):
            guard w.biometry == .faceID else { return Words(.plain, "Use Touch ID", left) }
            return Words(.plain, "Look at the \(w.name)", "Face ID signs this \(noun(v?.kind ?? .unknown)). \(left)")
        case .waitingForOwner(.password): return Words(.plain, "Enter the login password", "macOS asks for it in its own window. \(left)")
        case .waitingForOwner(.yubiKey): return Words(.plain, "Touch the YubiKey", left)
        case .sending(.approve): return Words(.busy, "Sending the signature")
        case .sending(.deny): return Words(.busy, "Sending your Deny")
        case .approved: return approved(v, relay: relay, until: until, signedID: signedID)
        case .denied: return Words(.gray, "Denied. Nothing was signed.")
        case .denyNotSent:
            let on = v?.claims.plainOthers.map { " on \($0)" } ?? ""
            return Words(.notice, "Your Deny did not reach \(relay)", "The request can still be open\(on). \(left)")
        case .tooLate(let by): return Words(.notice, "Too late: approved on \(by.map(device) ?? "this \(w.name)")", "The signature was already sent.")
        case .elsewhere(let answer, let on):
            return Words(.gray, "\(answer == .approve ? "Approved" : "Denied") on \(on.map(device) ?? "this \(w.name)")")
        case .timeUp(gaveUp: false): return Words(.gray, "The time is over", "Asking \(relay) how it ended.")
        case .timeUp(gaveUp: true): return Words(.gray, "The time is over", "\(relay) did not say how it ended.")
        case .expired: return Words(.gray, "Expired. Nothing was signed.", "Ask the agent to try again.")
        case .ended(let r): return ended(r, relay: relay)
        case .signFailed(let t):
            var r = signing(t, relay: relay, w)
            // On a line of its own, or the small panel breaks it in the middle.
            if t == .noTouch { r.sentence = r.sentence.map { "\($0)\n\(left)" } }
            return r
        case .notConfirmed(timeOver: false):
            return Words(.notice, "Signed, but not confirmed", "\(relay) did not reply. It may have the signature.")
        case .notConfirmed(timeOver: true):
            return Words(.notice, "Signed, but not confirmed", "The time is over. The signature may have been used.")
        case .pin(let s): return pin(s)
        case .noYubiKey(let key): return Words(.plain, "Plug in the YubiKey", "This request needs the key \(key).")
        case .notPaired: return Words(.gray, "Agent Sign cannot check this request", "Nothing can be signed here.")
        case .deviceLocked: return Words(.gray, "Unlock this \(w.name)", "Then open \(w.app) to see the request.")
        }
    }

    public static let notPairedAct = "Not from a paired relay"

    /// The symbol of a result line, when it is not the one of its tone.
    static func resultSymbol(_ p: RequestPhase, _ w: DeviceWords) -> String? {
        switch p {
        case .waitingForOwner(.biometry): return w.biometry == .faceID ? "faceid" : "touchid"
        case .waitingForOwner(.password): return "ellipsis.rectangle"
        case .waitingForOwner(.yubiKey): return "hand.tap.fill"
        case .timeUp, .expired: return "hourglass"
        // The relay gives the name of the other device, not its kind. The usual pair is a Mac and
        // an iPhone.
        case .elsewhere(_, let on): return w.isMac == (on == nil) ? "laptopcomputer" : "iphone"
        case .pin(.first), .pin(.reload): return "key.horizontal.fill"
        case .noYubiKey: return "cable.connector.slash"
        case .notPaired: return "questionmark.circle"
        default: return nil
        }
    }

    /// The symbol on Approve: what the owner uses next.
    static func symbol(_ x: RequestPhase.Waiting, _ w: DeviceWords) -> String {
        switch x {
        case .biometry: return w.biometry == .faceID ? "faceid" : "touchid"
        case .password: return "ellipsis.rectangle"
        case .yubiKey: return "key.horizontal.fill"
        }
    }

    // MARK: The last line of the desk card

    public static let stopTyping = "Stop typing to answer."

    public enum DeskKeys: Equatable, Sendable {
        case returnAndEsc, escOnly, refused, pin
    }

    public static func deskKeys(_ k: DeskKeys, hasKeyboard: Bool) -> String {
        switch (k, hasKeyboard) {
        case (.returnAndEsc, false): return "Click the card to use Return and Esc."
        case (.returnAndEsc, true): return "Return approves. Esc denies."
        case (.escOnly, false): return "Click the card to use Esc."
        case (.escOnly, true): return "Esc denies."
        case (.refused, false): return "Click the card to use Return or Esc."
        case (.refused, true): return "Return and Esc deny."
        case (.pin, false): return "Click the field to type the PIN."
        case (.pin, true): return "Return unlocks. Esc denies."
        }
    }

    // MARK: Banners

    public struct Banner: Equatable, Sendable {
        public var title: String
        public var body: String
        /// No sound, and the passive level: there is nothing to do.
        public var quiet: Bool

        init(_ title: String, _ body: String, quiet: Bool = false) {
            self.title = title
            self.body = body
            self.quiet = quiet
        }

        public static func noFetch(relay: String) -> Banner {
            .init("Request from \(relay)", "Cannot get the details: no answer from \(relay). Open Agent Sign to try again.")
        }
        public static func timeout(relay: String) -> Banner {
            .init("Request from \(relay)", "Press and hold to get the details.")
        }
        /// An old push from a relay that is not paired.
        public static let unpaired = Banner("Not from a paired relay",
                                            "A push came from a relay that is not paired. Open Agent Sign for help.", quiet: true)
        public static let empty = Banner("Empty push", "The push names no request. Open Agent Sign to see what waits.", quiet: true)
        /// The fixed text of the push itself.
        public static let raw = Banner("Agent Sign", "A request is waiting. Open Agent Sign.")
        /// A sealed push that no key opens.
        public static let unknownPush = Banner("Agent Sign", "Not from a paired relay. Ignored.", quiet: true)
        /// A sealed push that opens, for a request that is over.
        public static let over = Banner("Agent Sign", "This request has ended.", quiet: true)
        /// In place of the text when previews are hidden.
        public static let hidden = "Approval request"
        /// In the app, after a tap on the banner of a relay that is not paired.
        public static let unpairedTap = "This relay is not paired with this iPhone."
    }

    /// The banner of a checked request. The worst danger comes first, in the first words.
    /// `ended`: how the request ended, when it did.
    public static func banner(_ v: Review, ended: RequestPhase? = nil) -> Banner {
        let hold = "Press and hold to review."
        if let why = v.refusal {
            let short = reason(why, relay: v.relayName, .iPhone).short
            return Banner("Refused: \(kind(v.kind))", "\(sentence(capital(short))) \(hold)")
        }
        if let ended { return endedBanner(v, ended) }
        switch v.facts {
        case .login(let f)?:
            let plain = HostName.isPlainUser(f.account)
            let user = plain ? "as \(f.account)" : "with an unusual user name"
            switch f.host {
            case .unknown: return Banner("Unknown host: log in \(user)", "Agent Sign does not know the host key. \(hold)")
            case .differentKey(let name, _):
                return Banner("Different key: log in \(user)", "This is not the key you trust for \(name). \(hold)")
            case .trusted(let name):
                if f.forwarded { return Banner("Forwarded agent: \(name) \(user)", "Another machine may have asked. \(hold)") }
                return Banner(oneLine(v), hold)
            }
        case .git(let f)? where f.isRelease:
            let text = String(f.subject.dropFirst(GitObject.releasePrefix.count))
            return Banner("Release commit \(quoted(text))", "It can update every part of Agent Sign. \(hold)")
        case .access?: return Banner(oneLine(v), "You pick the time. \(hold)")
        default: return Banner(oneLine(v), hold)
        }
    }

    private static func endedBanner(_ v: Review, _ p: RequestPhase) -> Banner {
        let k = kind(v.kind), nothing = "Nothing to do."
        switch p {
        case .elsewhere(let answer, let on):
            return Banner("\(k): \(answer == .approve ? "approved" : "denied") on \(on.map(device) ?? "this iPhone")", nothing, quiet: true)
        case .approved: return Banner("\(k): approved on this iPhone", nothing, quiet: true)
        case .denied: return Banner("\(k): denied on this iPhone", nothing, quiet: true)
        case .expired: return Banner("\(k): expired", "Nobody answered. Nothing was signed.", quiet: true)
        default: return Banner("\(k): ended", nothing, quiet: true)
        }
    }

    static func capital(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    // MARK: Trust this host key

    public enum Trust {
        public static let title = "Trust this host key"
        public static let compareFirst = Words(.plain, "Compare the key first. On the server, run:",
                                               command: "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")
        public static let hostKey = "Host key"
        public static let field = "Host name"
        public static let effect = "Later logins to this key show this name, with no warning."
        public static let compareLink = "Compare with a fingerprint…"
        public static let compareField = "Fingerprint from the server, if you want Agent Sign to compare it"
        public static let same = Words(.ok, "It is the same key.")
        public static let notSame = Words(.danger, "It is another key. Do not trust it.")
        public static let requestEnded = "The request ended. You can still trust this key."

        /// What stands under the field.
        public static func note(_ c: HostName.Choice, typed: String) -> Words? {
            switch c {
            case .empty, .ok: return nil
            case .bad: return Words(.danger, "Use letters, digits, dot, dash and underscore only.")
            case .second(let name): return Words(.notice, "You trust another key as \(name). This adds a second key for it.")
            case .near(let name): return Words(.notice, "This looks like \(name), which you trust with another key. Check each letter.")
            }
        }

        public static func button(_ c: HostName.Choice, typed: String) -> String {
            let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
            switch c {
            case .empty, .bad: return "Trust this key"
            case .second(let stored): return "Trust as a second key of “\(stored)”"
            case .near, .ok: return "Trust as “\(name)”"
            }
        }

        /// Compares a pasted fingerprint. Nil: the field is empty.
        public static func compare(_ pasted: String, with fingerprint: String) -> Words? {
            // The whole line of ssh-keygen is fine too: "256 SHA256:... host (ED25519)".
            let words = pasted.split(whereSeparator: \.isWhitespace)
            guard !words.isEmpty else { return nil }
            return words.contains { $0 == fingerprint } ? same : notSame
        }
    }

    // MARK: Keys

    public enum Keys {
        public static func notMade(_ reason: String) -> Words { Words(.danger, "The keys were not made", reason) }
        /// The reason of iOS is for the details: it says nothing to most owners.
        public static let pushDidNotStart = Words(.notice, "Banners do not work yet",
                                                  "You see requests only while this app is open.")
        public static let ownerCheckFailed = Words(.notice, "The owner check failed", "Nothing was deleted.")
        public static func notDeleted(_ key: String, _ reason: String) -> Words { Words(.danger, "\(key) was not deleted", reason) }
        public static let anotherChange = Words(.notice, "Another key change is running", "Wait for it to end.")
        public static let twoYubiKeys = "Two YubiKeys are plugged in. Leave only one in, then try again."
        public static func wrongYubiKey(slot: String) -> String { "This YubiKey has another key in slot \(slot). Nothing was deleted." }
        public static let ownManagementKey = "This YubiKey has its own management key. Use ykman."
        public static let oldFirmware = "This YubiKey cannot delete a key. Agent Sign deleted its certificate, and the key stays hidden in the slot."
        public static let updateRuns = Words(.notice, "An update is running", "Try again after the restart.")
        public static func cannotRead(_ w: DeviceWords) -> Words {
            Words(.notice, "Agent Sign cannot read its keys", "Unlock this \(w.name), then try again.")
        }
        public static func slotNotEmpty(_ slot: String) -> Words {
            Words(.notice, "Slot \(slot) is not empty", "Agent Sign makes a key only in an empty slot.")
        }
        public static func cannotReadSlot(_ slot: String) -> Words { Words(.notice, "Cannot read slot \(slot)", "Nothing was changed.") }
        public static func noCertificate(slot: String, command: String) -> Words {
            Words(.danger, "The key was made, but its certificate was not",
                  "Slot \(slot) now has a key that cannot be used. To clear the slot:", command: command)
        }
        public static let noSerial = Words(.notice, "Cannot read the serial of the YubiKey", "Nothing was changed.")
        public static func cannotReadFiles(_ path: String) -> Words {
            Words(.danger, "Agent Sign cannot read its files", "\(path). Nothing was changed.")
        }
        public static func fileExists(_ path: String) -> Words {
            Words(.notice, "A key file with this name exists", "Use another label, or move \(path) away.")
        }
    }
}
