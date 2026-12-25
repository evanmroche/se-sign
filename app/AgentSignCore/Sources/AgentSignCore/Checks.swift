import CryptoKit
import Foundation

/// What the app shows for a request, built only from checks the app ran itself
/// (design: "The checks"). Text that only the relay vouches for has the `.vmSays` style.
public struct Review: Equatable {
    public enum Status: Equatable {
        /// Every check passed. The card offers Approve.
        case approvable
        /// A check failed. The card shows the reason and offers no Approve.
        /// The text is the technical one. `refusal` has the reason that `CardText` explains.
        case refused(String)
        /// The request is no longer pending (approved, denied, expired, failed).
        case finished(String)
    }

    public struct Row: Equatable, Identifiable {
        public enum Style: Equatable { case plain, mono, vmSays, warning, danger }
        public var icon: String
        public var label: String
        public var value: String
        public var style: Style
        public var id: String { label + value }

        public init(_ icon: String, _ label: String, _ value: String, _ style: Style = .plain) {
            self.icon = icon
            self.label = label
            self.value = value
            self.style = style
        }
    }

    /// The key name, which is also the method: "login", "git".
    public var method: String
    public var status: Status
    /// What is asked: the word in the card's header.
    public var kind = RequestKind.unknown
    /// What this device read and checked. Nil when a check failed before that.
    public var facts: RequestFacts?
    /// The relay and the account that ask. Nil when the request names another relay.
    public var origin: RequestOrigin?
    /// What only the relay says.
    public var claims = RelayClaims()
    /// "SSH LOGIN" or "GIT SIGNATURE".
    public var kindLabel: String
    /// The SF Symbol for lists.
    public var icon: String
    /// The start of the banner title, for example "SSH login" or "Sign commit".
    public var verb: String
    /// "root@server" or the commit subject.
    public var title: String
    public var rows: [Row]
    /// The message body, after the subject. Empty for a login.
    public var body: [String]
    /// Set when a login host key is not pinned, so the card can offer "Trust this host".
    public var unknownHostKey: String?
    /// A name for that host, from the command the relay host says it ran ("ssh server" gives "server").
    public var suggestedHostName: String?
    public var relayName: String
    /// Times the owner can pick, in seconds (from the method). Empty: no choice.
    public var durations: [Int] = []

    public var bannerTitle: String {
        switch status {
        case .refused: return "Refused request from \(relayName)"
        case .finished(let s): return "\(verb): \(s)"
        case .approvable: return "\(verb): \(title)"
        }
    }

    public var bannerBody: String {
        switch status {
        case .refused(let why): return "\(why). Press and hold for details."
        case .finished: return "Nothing to approve."
        case .approvable: return "Press and hold to review and approve."
        }
    }

    private var refusedFor: Refusal?

    mutating func refuse(_ why: Refusal) {
        status = .refused(why.technical)
        refusedFor = why
    }

    /// Why the request is refused, or nil when it is not.
    public var refusal: Refusal? {
        guard case .refused(let text) = status else { return nil }
        if let refusedFor, refusedFor.technical == text { return refusedFor }
        return .other(text)
    }

    /// "One time", "15 min", "1 h", "4 h", "8 h".
    public static func durationLabel(_ seconds: Int) -> String {
        if seconds == SSHCertCheck.oneTime { return "One time" }
        return seconds < 3600 ? "\(seconds / 60) min" : "\(seconds / 3600) h"
    }

    public init(method: String, status: Status, kindLabel: String, icon: String, verb: String, title: String,
                rows: [Row], body: [String], unknownHostKey: String?, relayName: String, durations: [Int] = [],
                suggestedHostName: String? = nil) {
        self.method = method
        self.status = status
        self.kindLabel = kindLabel
        self.icon = icon
        self.verb = verb
        self.title = title
        self.rows = rows
        self.body = body
        self.unknownHostKey = unknownHostKey
        self.relayName = relayName
        self.durations = durations
        self.suggestedHostName = suggestedHostName
    }
}

/// What a request asks for.
public enum RequestKind: String, Codable, Sendable { case login, commit, tag, access, unknown }

/// What this device read in a request, and checked. The texts are whole and ready to draw: one
/// line each, and hidden characters show as U+FFFD.
public enum RequestFacts: Equatable {
    case login(LoginFacts)
    case git(GitFacts)
    case access(AccessFacts)
}

public struct LoginFacts: Equatable {
    public enum Host: Equatable {
        /// The owner's name for the key.
        case trusted(String)
        case unknown
        /// The ssh command names a host that the owner trusts with other keys. `name` is the
        /// owner's own spelling, `trusted` the fingerprints of those keys.
        case differentKey(name: String, trusted: [String])
    }

    public var host: Host
    /// Of the plain host key, also when the server sent a certificate.
    public var fingerprint: String
    /// The account that a server logs in: the text before the first ":".
    public var account: String
    /// The rest, with its ":". Most servers ignore it.
    public var extra: String?
    public var service: String
    public var isCertificate: Bool
    /// True when the signed login itself names the host key.
    public var namesHostKey: Bool
    /// True when an agent on the path was forwarded.
    public var forwarded: Bool
    /// What this device knows about the trusted key.
    public var pin: PinInfo?
    /// The names that this Mac's known_hosts gives the key.
    public var knownAs: [String] = []
}

public struct GitFacts: Equatable {
    public struct Tag: Equatable {
        public var name: String
        /// The full ID of what the tag points to, and its type.
        public var object: String
        public var objectType: String
    }
    /// A header that git does not always write.
    public struct Field: Equatable {
        public var name: String
        public var count: Int
    }

    /// Nil for a commit.
    public var tag: Tag?
    /// The first line of the message. Empty: no message.
    public var subject: String
    /// The first line has only spaces that git does not skip.
    public var subjectIsBlank: Bool
    /// Every line after the subject.
    public var body: [String]
    /// The author, or the tagger. A tag can have none.
    public var author: String?
    /// The committer, when it is not the author.
    public var otherCommitter: String?
    public var tree: String?
    public var parents: Int
    public var unusualFields: [Field]
    /// Variation selectors with no emoji before them.
    public var strayMarks: Int
    /// A commit that relays and Macs install as an update of Agent Sign.
    public var isRelease: Bool
    /// The relay sent a remote that can be shown, or one that cannot.
    public var showsRemote: Bool
    public var remoteHidden: Bool
    /// The same for the same content with other dates, so a second try is known again.
    public var contentID: String
}

public struct AccessFacts: Equatable {
    /// The key that gets the certificate.
    public var fingerprint: String
    public var principal: String
}

/// What a device keeps about a trusted host key, next to its name. Every field can be unknown.
public struct PinInfo: Equatable, Codable, Sendable {
    public var trusted: Date?
    /// The relay whose request it was trusted on.
    public var relay: String?
    /// True after a login that named this key and passed the checks.
    public var namedHostKey: Bool?

    public init(trusted: Date? = nil, relay: String? = nil, namedHostKey: Bool? = nil) {
        self.trusted = trusted
        self.relay = relay
        self.namedHostKey = namedHostKey
    }
}

/// Why a request is refused. `CardText.refusal` has the words for each one.
public enum Refusal: Equatable, Sendable {
    case anotherRelay, badID, badBase64, unknownKey
    case notLogin, loginNamesAnotherKey, userName, noUser, noHostBinding, anotherSession,
         loginNamesAnotherHost, hostKeyType, hostSignature
    /// known_hosts of this Mac marks the host key as revoked, in this file.
    case revoked(file: String)
    case notSignature, namespace(String), hash(String), noPayload, payloadMismatch, notGitObject, hiddenCharacters
    case notPublicKey, certKeyType(String), renamed(String)
    /// The relay sent other content for a request that is on the screen.
    case changed
    /// The relay answered with another request.
    case anotherRequest
    /// A text with no words of its own.
    case other(String)

    /// The short text for logs and details.
    public var technical: String {
        switch self {
        case .anotherRelay: return "Request names another relay"
        case .badID: return "Request ID is not valid"
        case .badBase64: return "Request is not valid base64"
        case .unknownKey: return "Unknown key"
        case .notLogin: return "Not a login request"
        case .loginNamesAnotherKey: return "Login request names another key"
        case .userName: return "User name is too long or has hidden characters"
        case .noUser: return "Login names no user"
        case .noHostBinding: return "No host binding"
        case .anotherSession: return "Host binding is for another session"
        case .loginNamesAnotherHost: return "Login names another host key"
        case .hostKeyType: return "Host key is of a type Agent Sign cannot check"
        case .hostSignature: return "Host signature does not verify"
        case .revoked(let file): return "\(file) marks the host key as revoked"
        case .notSignature: return "Not a signature request"
        case .namespace(let x): return "Namespace is \(x), not git"
        case .hash(let x): return "Hash is \(x), not sha512"
        case .noPayload: return "No payload to check"
        case .payloadMismatch: return "Payload does not match"
        case .notGitObject: return "Payload is not a git object"
        case .hiddenCharacters: return "Commit text has hidden control characters"
        case .notPublicKey: return "Not a public key"
        case .certKeyType(let type): return "Cannot certify a \(type) key"
        case .renamed(let x): return "The relay was renamed to \(x). Pair it again"
        case .changed: return "The relay changed this request"
        case .anotherRequest: return "The relay answered with another request"
        case .other(let text): return text
        }
    }
}

/// The phone's own public keys and pinned hosts, which the checks compare against.
public struct CheckContext {
    /// Key name to SSH public key blob, for every signing key on the phone.
    public var keyBlobs: [String: Data]
    /// Host key fingerprint ("SHA256:...") to the owner's name for it.
    public var hostPins: [String: String]
    /// Fingerprint to what else this device knows about the pin.
    public var pinInfo: [String: PinInfo]
    public var now: Date

    public init(keyBlobs: [String: Data], hostPins: [String: String], pinInfo: [String: PinInfo] = [:], now: Date = Date()) {
        self.keyBlobs = keyBlobs
        self.hostPins = hostPins
        self.pinInfo = pinInfo
        self.now = now
    }

    /// True when a pinned host key already has this name. A second key under the same name can be
    /// the same server (ed25519 and RSA), or another server that takes the name.
    public func hostNameInUse(_ name: String) -> Bool {
        hostPins.values.contains { HostName.same($0, name) }
    }
}

extension SignRequest {
    /// True when `id` has the form that every relay makes: 16 bytes as base64url, 22 characters.
    /// The ID goes into a certificate's key ID, which the server's session cap reads, so any
    /// other text is refused.
    public var hasValidID: Bool {
        guard id.utf8.count == 22, let b = Data(base64URL: id) else { return false }
        return b.count == 16 && b.base64URL == id
    }

    /// True when `later` is this request with, at most, another state and result. The relay sets
    /// every other field once, so any other change on a request that is on the screen is refused.
    public func sameContent(as later: SignRequest) -> Bool {
        var a = self
        a.state = later.state
        a.result = later.result
        return a == later
    }
}

/// One method: what one key may sign, and how the card shows it (design: "Adding a method").
/// A check must refuse any data it does not fully understand.
public protocol RequestCheck {
    /// The key name this method signs with. It is also the request's `key`.
    var keyName: String { get }
    var kindLabel: String { get }
    var icon: String { get }
    var verb: String { get }
    var kind: RequestKind { get }
    /// Fills in `review` from `data`. Sets `.approvable` only when every check passed.
    func check(_ review: inout Review, request: SignRequest, data: Data, context: CheckContext)
    /// Times the owner can pick on the card, in seconds. Empty: no choice.
    var durations: [Int] { get }
    /// What Approve sends as `signature`. Runs after Face ID would be shown, off the main thread.
    func answer(request: SignRequest, data: Data, relay: Relay, duration: Int?) throws -> Data
}

public extension RequestCheck {
    var durations: [Int] { [] }

    /// The default answer: an SSH signature over `data` with the method's key.
    func answer(request: SignRequest, data: Data, relay: Relay, duration: Int?) throws -> Data {
        guard let key = PhoneKey(name: keyName) else { throw KeyError("No key for \(keyName)") }
        return try Keys.sshSign(key, data)
    }
}

public enum Checks {
    /// Every method the app knows. To add one, write a RequestCheck and list it here.
    /// The phone's methods, and the desk signer's YubiKey methods (design: "Several signer
    /// devices"). A device only ever has keys for its own methods, so the others refuse there.
    public static let all: [RequestCheck] = [
        SSHLoginCheck(), GitSignatureCheck(), SSHCertCheck(),
        // YubiKey keys: the owner's setup uses one PIV key for both SSH logins and git
        // signatures (GitHub logs in with the 9c signing key), so these pick the check from the
        // data. Each check is still the full check for its kind.
        LoginOrSignatureCheck(keyName: "yk-login"), LoginOrSignatureCheck(keyName: "yk-git"),
        SSHLoginCheck(keyName: "mac-login"), GitSignatureCheck(keyName: "mac-git"),
        // The YubiKey as an SSH certificate authority, like the phone's ssh-ca.
        SSHCertCheck(keyName: "yk-ca"),
    ]

    /// The method for a key name. A listed method wins. Otherwise the kind in the name picks the
    /// full check for that kind (design: "Adding and deleting keys"): the phone's "login-work" is
    /// checked like "login", and the desk's "mac-git-oss" like "mac-git". Any other name has no
    /// method, so its requests are refused.
    public static func check(for keyName: String) -> RequestCheck? {
        if let m = all.first(where: { $0.keyName == keyName }) { return m }
        if let k = KeyNames.phoneKind(keyName) ?? KeyNames.macKind(keyName) {
            switch k {
            case .login: return SSHLoginCheck(keyName: keyName)
            case .git: return GitSignatureCheck(keyName: keyName)
            case .sshCA: return SSHCertCheck(keyName: keyName)
            }
        }
        return nil
    }

    /// Runs the common checks, then the method's own checks.
    public static func review(_ r: SignRequest, relay: Relay, context c: CheckContext) -> Review {
        let m = check(for: r.key)
        // The first status shows only when a check sets none.
        var review = Review(method: r.key, status: .refused("Unknown request"), kindLabel: m?.kindLabel ?? "REQUEST",
                            icon: m?.icon ?? "questionmark.circle", verb: m?.verb ?? "Request",
                            title: m?.verb ?? "Unknown request", rows: [], body: [], unknownHostKey: nil,
                            relayName: relay.name)
        review.kind = m?.kind ?? .unknown
        // The relay must be the one that signed the response.
        guard r.rk == relay.rk else { review.refuse(.anotherRelay); return review }
        // Every answer of a relay is verified with its pinned key before it gets here (RelayClient).
        review.origin = RequestOrigin(r, relay: relay)
        review.claims = RelayClaims(r)
        guard r.hasValidID else { review.refuse(.badID); return review }
        guard let data = Data(base64Encoded: r.data), let pk = Data(base64Encoded: r.publicKey) else {
            review.refuse(.badBase64)
            return review
        }
        // A key with no method refuses everything, and the key must be this phone's own.
        guard let m else { review.refuse(.unknownKey); return review }
        guard let mine = c.keyBlobs[m.keyName], pk == mine else { review.refuse(.unknownKey); return review }
        m.check(&review, request: r, data: data, context: c)
        review.durations = m.durations
        review.fillOldCard(r)
        if case .refused = review.status { return review }
        if r.state != "pending" {
            // A sign-any request answered on another device ends as failed, with "approved on
            // <device>" or "denied on <device>". Say that, not "Failed".
            let result = r.result.map { ShownText.clean($0) }
            if let res = result, res.hasPrefix("approved on ") || res.hasPrefix("denied on ") {
                review.status = .finished(res.prefix(1).uppercased() + res.dropFirst())
            } else {
                review.status = .finished(ShownText.clean(r.state, max: 32).capitalized + (result.map { ": \($0)" } ?? ""))
            }
        } else if c.now.timeIntervalSince1970 >= Double(r.expires) {
            review.status = .finished("Expired")
        }
        return review
    }
}

/// A git commit or tag object: header lines, a blank line, then the message.
///
/// The first header line decides the type, as it does for git: `tree` starts a commit, `object`
/// starts a tag. Each type then has a fixed order of headers, the order git writes:
/// - commit: `tree`, any number of `parent`, `author`, `committer`, then optional extra headers
///   (`encoding`, `mergetag`, unknown ones), which the card warns about.
/// - tag: `object`, `type`, `tag`, then an optional `tagger`, and nothing else.
/// Any other order, a missing or repeated header, and a header of the other type are refused, so
/// one object can never look like the other.
public struct GitObject {
    public private(set) var headers: [String: [String]] = [:]
    public private(set) var subject = ""
    public private(set) var bodyLines: [String] = []
    public private(set) var isTag = false
    /// The subject as git and the updaters read it, with no change.
    /// Compare bytes: a combining mark must not hide the end of the marker.
    var isRelease: Bool { !isTag && subject.utf8.starts(with: Self.releasePrefix.utf8) }
    static let releasePrefix = "Agent Sign release: "

    /// The headers with a fixed place. An extra header never has one of these names.
    static let fixedHeaders: Set<String> = ["tree", "parent", "author", "committer", "object", "type", "tag", "tagger"]
    /// The most different header names in one object. git writes fewer than ten.
    static let maxHeaderNames = 64

    /// Reads the lines as bytes, as git does: a combining mark after a space or a newline must
    /// not change where a header starts or ends.
    public init?(_ data: Data) {
        guard String(data: data, encoding: .utf8) != nil else { return nil }
        let text = { (line: ArraySlice<UInt8>) in String(decoding: line, as: UTF8.self) }
        let lines = [UInt8](data).split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        guard let end = lines.firstIndex(where: \.isEmpty) else { return nil }
        var fields: [(name: String, value: String)] = []
        for line in lines[..<end] {
            if line.first == UInt8(ascii: " ") {
                // A continuation line (mergetag, gpgsig). It belongs to the extra header before it.
                guard let last = fields.last, !Self.fixedHeaders.contains(last.name) else { return nil }
                continue
            }
            guard let sp = line.firstIndex(of: UInt8(ascii: " ")) else { return nil }
            let name = text(line[..<sp]), value = text(line[(sp + 1)...])
            fields.append((name, value))
            headers[name, default: []].append(value)
            guard headers.count <= Self.maxHeaderNames else { return nil }
        }

        var rest = fields[...]
        func take(_ name: String) -> String? {
            guard let f = rest.first, f.name == name, !f.value.isEmpty else { return nil }
            rest.removeFirst()
            return f.value
        }
        if fields.first?.name == "object" {
            isTag = true
            guard let object = take("object"), Self.isHash(object),
                  let type = take("type"), ["commit", "tree", "blob", "tag"].contains(type),
                  take("tag") != nil else { return nil }
            _ = take("tagger")
            guard rest.isEmpty else { return nil }
        } else {
            guard let tree = take("tree"), Self.isHash(tree) else { return nil }
            while let parent = take("parent") {
                guard Self.isHash(parent) else { return nil }
            }
            guard take("author") != nil, take("committer") != nil,
                  !rest.contains(where: { Self.fixedHeaders.contains($0.name) }) else { return nil }
        }

        // Lines with only ASCII spaces count as blank, as they do for git. git keeps a line of
        // other spaces (U+00A0, U+3000), so it stays here too. Slices only: removing lines from
        // the front of an array one by one takes quadratic time.
        let blank = { (line: ArraySlice<UInt8>) in line.allSatisfy { $0 == 0x20 || $0 == 0x09 || $0 == 0x0D } }
        let message = lines[(end + 1)...].drop(while: blank)
        subject = message.first.map(text) ?? ""
        var body = message.dropFirst().drop(while: blank)
        while let last = body.last, blank(last) { body.removeLast() }
        bodyLines = body.map(text)
    }

    /// A full object ID: SHA-1 or SHA-256, in lowercase hex.
    static func isHash(_ s: String) -> Bool {
        (s.utf8.count == 40 || s.utf8.count == 64)
            && s.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains($0) }
    }

    /// "Alex Doe <a@x> 1797465600 -0800" -> "Alex Doe <a@x>". The date is the signer's own
    /// claim, so the card leaves it out. Text that does not end in a real date stays whole.
    public static func who(_ s: String) -> String {
        let parts = s.split(separator: " ", omittingEmptySubsequences: false)
        let digits = { (t: Substring) in !t.isEmpty && t.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) } }
        guard parts.count >= 3, let zone = parts.last, zone.utf8.count == 5, zone.hasPrefix("+") || zone.hasPrefix("-"),
              digits(zone.dropFirst()), digits(parts[parts.count - 2]) else { return s }
        return parts.dropLast(2).joined(separator: " ")
    }
}

/// A key that may sign both SSH logins and git signatures (a YubiKey PIV key used both ways).
/// Data that starts with "SSHSIG" gets the git signature check, and anything else the SSH login
/// check. Neither check is weakened: each still refuses what it does not fully understand.
public struct LoginOrSignatureCheck: RequestCheck {
    public init(keyName: String) { self.keyName = keyName }
    public let keyName: String
    public var kindLabel: String { "YUBIKEY" }
    public var icon: String { "key.fill" }
    public var verb: String { "YubiKey" }
    public var kind: RequestKind { .unknown }

    public func check(_ review: inout Review, request: SignRequest, data: Data, context: CheckContext) {
        let isSig = data.count > 6 && data.prefix(6) == Data("SSHSIG".utf8)
        let inner: RequestCheck = isSig ? GitSignatureCheck(keyName: keyName) : SSHLoginCheck(keyName: keyName)
        review.kindLabel = inner.kindLabel
        review.icon = inner.icon
        review.verb = inner.verb
        review.kind = inner.kind
        review.title = inner.verb
        inner.check(&review, request: request, data: data, context: context)
    }
}

