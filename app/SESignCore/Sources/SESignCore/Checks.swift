import CryptoKit
import Foundation

/// What the app shows for a request, built only from checks the app ran itself
/// (design: "The checks"). Text that only the relay vouches for has the `.vmSays` style.
public struct Review: Equatable {
    public enum Status: Equatable {
        /// Every check passed. The card offers Approve.
        case approvable
        /// A check failed. The card shows the reason and offers no Approve.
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

    mutating func refuse(_ why: String) { status = .refused(why) }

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

/// The phone's own public keys and pinned hosts, which the checks compare against.
public struct CheckContext {
    /// Key name to SSH public key blob, for every signing key on the phone.
    public var keyBlobs: [String: Data]
    /// Host key fingerprint ("SHA256:...") to the owner's name for it.
    public var hostPins: [String: String]
    public var now: Date

    public init(keyBlobs: [String: Data], hostPins: [String: String], now: Date = Date()) {
        self.keyBlobs = keyBlobs
        self.hostPins = hostPins
        self.now = now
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
        var review = Review(method: r.key, status: .refused("Unknown request"), kindLabel: m?.kindLabel ?? "REQUEST",
                            icon: m?.icon ?? "questionmark.circle", verb: m?.verb ?? "Request",
                            title: m?.verb ?? "Unknown request", rows: [], body: [], unknownHostKey: nil,
                            relayName: relay.name)
        // The relay must be the one that signed the response.
        guard r.rk == relay.rk else { review.refuse("Request names another relay"); return review }
        guard let data = Data(base64Encoded: r.data), let pk = Data(base64Encoded: r.publicKey) else {
            review.refuse("Request is not valid base64")
            return review
        }
        // A key with no method refuses everything, and the key must be this phone's own.
        guard let m else { review.refuse("Unknown key"); return review }
        guard let mine = c.keyBlobs[m.keyName], pk == mine else { review.refuse("Unknown key"); return review }
        m.check(&review, request: r, data: data, context: c)
        review.durations = m.durations
        // The relay's name is in the card's header, so it gets no row.
        review.rows += callerRows(r)
        if case .refused = review.status { return review }
        if r.state != "pending" {
            // A sign-any request answered on another device ends as failed, with "approved on
            // <device>" or "denied on <device>". Say that, not "Failed".
            if let res = r.result, res.hasPrefix("approved on ") || res.hasPrefix("denied on ") {
                review.status = .finished(res.prefix(1).uppercased() + res.dropFirst())
            } else {
                review.status = .finished(r.state.capitalized + (r.result.map { ": \($0)" } ?? ""))
            }
        } else if c.now.timeIntervalSince1970 >= Double(r.expires) {
            review.status = .finished("Expired")
        }
        return review
    }

    // MARK: Caller (the relay host's claim)

    /// "git < bash < claude, as dev": at most 3 programs of the chain, and the user. No pid.
    static func callerRows(_ r: SignRequest) -> [Review.Row] {
        guard let c = r.caller else { return [] }
        var parts: [String] = []
        if let chain = c.chain, !chain.isEmpty {
            parts.append(chain.prefix(3).joined(separator: " < ") + (chain.count > 3 ? " < ..." : ""))
        }
        if let u = c.user { parts.append("as \(u)") }
        guard !parts.isEmpty else { return [] }
        return [.init("terminal", "Caller", parts.joined(separator: ", "), .vmSays)]
    }
}

/// A git commit or tag object: header lines, a blank line, then the message.
public struct GitObject {
    public var headers: [String: [String]] = [:]
    public var subject = ""
    public var bodyLines: [String] = []
    public var isTag: Bool { headers["object"] != nil && headers["tree"] == nil }

    public init?(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\n")
        var i = 0
        var lastKey: String?
        while i < lines.count, !lines[i].isEmpty {
            let line = lines[i]
            if line.hasPrefix(" ") {
                // A continuation line (mergetag, gpgsig). It belongs to the last header.
                guard lastKey != nil else { return nil }
            } else {
                guard let sp = line.firstIndex(of: " ") else { return nil }
                let k = String(line[..<sp])
                headers[k, default: []].append(String(line[line.index(after: sp)...]))
                lastKey = k
            }
            i += 1
        }
        guard headers["tree"] != nil || headers["object"] != nil else { return nil }
        let message = lines.dropFirst(i + 1)
        let nonEmpty = message.drop(while: { $0.isEmpty })
        subject = nonEmpty.first ?? ""
        var rest = Array(nonEmpty.dropFirst())
        while rest.first?.isEmpty == true { rest.removeFirst() }
        while rest.last?.isEmpty == true { rest.removeLast() }
        bodyLines = rest
    }

    /// "Alex Doe <a@x> 1797465600 -0800" -> "Alex Doe <a@x>". The date is the signer's own
    /// claim, so the card leaves it out.
    public static func who(_ s: String) -> String {
        let parts = s.split(separator: " ")
        guard parts.count >= 3, TimeInterval(parts[parts.count - 2]) != nil else { return s }
        return parts.dropLast(2).joined(separator: " ")
    }

    /// "Alex Doe <a@x> 1797465600 -0800" -> "Alex Doe <a@x>, 16 Dec 2026 13:00".
    public static func person(_ s: String) -> String {
        let parts = s.split(separator: " ")
        guard parts.count >= 3, let t = TimeInterval(parts[parts.count - 2]) else { return s }
        let who = parts.dropLast(2).joined(separator: " ")
        let f = DateFormatter()
        f.dateFormat = "d MMM yyyy HH:mm"
        return "\(who), \(f.string(from: Date(timeIntervalSince1970: t)))"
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

    public func check(_ review: inout Review, request: SignRequest, data: Data, context: CheckContext) {
        let isSig = data.count > 6 && data.prefix(6) == Data("SSHSIG".utf8)
        let inner: RequestCheck = isSig ? GitSignatureCheck(keyName: keyName) : SSHLoginCheck(keyName: keyName)
        review.kindLabel = inner.kindLabel
        review.icon = inner.icon
        review.verb = inner.verb
        review.title = inner.verb
        inner.check(&review, request: request, data: data, context: context)
    }
}

