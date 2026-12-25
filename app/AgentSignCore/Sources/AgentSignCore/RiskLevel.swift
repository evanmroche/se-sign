import CryptoKit
import Foundation

/// How much care a request needs. The card, the banner, the list and the menu all use this one
/// answer. No view decides.
public enum RiskLevel: Int, Comparable, Codable, Sendable {
    case routine, notice, noticeWithSwitch, high, refused

    public static func < (a: RiskLevel, b: RiskLevel) -> Bool { a.rawValue < b.rawValue }

    /// `picked`: the time picked for SSH access. Nil: the shortest, as on a new card.
    public static func of(_ review: Review, picked: Int? = nil) -> RiskLevel {
        Notice.all(review, picked: picked).map(\.level).max() ?? .routine
    }
}

/// A danger that the owner must accept with its own switch.
public enum Danger: String, Codable, Sendable, CaseIterable {
    case unknownHost, differentKey, forwardedAgent, release, access4h, access8h

    /// The danger of a time for SSH access.
    static func access(_ seconds: Int) -> Danger? {
        if seconds >= 8 * 3600 { return .access8h }
        return seconds >= 4 * 3600 ? .access4h : nil
    }
}

/// One thing about a request that the owner must read. `CardText.notice` has the words.
public enum Notice: Equatable {
    case refused(Refusal)
    case unknownHost
    /// The owner's name for the host that has other keys.
    case differentKey(String)
    case forwardedAgent
    case release
    /// SSH access for 4 h or more, in seconds.
    case longAccess(Int)
    case notSigned(SignTrouble)
    case deniedBefore(minutes: Int)
    /// Earlier logins to this host named the host key.
    case hostKeyNotNamed(String)
    case unusualUser(String)
    case extraText(String, user: String)
    case service(String)
    case field(String, count: Int)
    case moreFields(Int)
    case otherCommitter(author: String, committer: String)
    case tagOf(String)
    case longSubject(Int)
    /// `Author`, `Tagger` or `Committer`: the label of the row that has the name.
    case longPerson(String, Int)
    case longTagName(Int)
    case blankSubject
    case strayMarks(Int)
    case remoteNotShown
    /// The ssh command line asks for tunnels, or for a connection that stays.
    case opensMore([SSHCommandLine.Opening])
    /// This Mac cannot read its known_hosts, in this file.
    case knownHostsNotRead(String)
    /// The relay sent git objects that do not belong to this commit.
    case filesDoNotMatch

    public var danger: Danger? {
        switch self {
        case .unknownHost: return .unknownHost
        case .differentKey: return .differentKey
        case .forwardedAgent: return .forwardedAgent
        case .release: return .release
        case .longAccess(let s): return .access(s)
        default: return nil
        }
    }

    public var level: RiskLevel {
        if case .refused = self { return .refused }
        switch danger {
        case nil: return .notice
        case .access4h?: return .noticeWithSwitch
        default: return .high
        }
    }

    /// The most unusual fields that get a notice of their own.
    static let maxFields = 4

    /// Everything to say about a request, the worst first. A refused request says only why.
    static func all(_ review: Review, picked: Int? = nil, notSigned: SignTrouble? = nil, deniedMinutesAgo: Int? = nil) -> [Notice] {
        if let why = review.refusal { return [.refused(why)] }
        var out: [Notice] = []
        if let notSigned { out.append(.notSigned(notSigned)) }
        if let m = deniedMinutesAgo { out.append(.deniedBefore(minutes: m)) }
        switch review.facts {
        case .login(let f)?:
            out += login(f)
            if !review.claims.openings.isEmpty { out.append(.opensMore(review.claims.openings)) }
        case .git(let f)?: out += git(f)
        case .access?:
            if let s = review.time(picked: picked), Danger.access(s) != nil { out.append(.longAccess(s)) }
        case nil: break
        }
        // A stable sort: the order inside one level stays.
        return out.enumerated().sorted { ($1.element.level, $0.offset) < ($0.element.level, $1.offset) }.map(\.element)
    }

    private static func login(_ f: LoginFacts) -> [Notice] {
        var out: [Notice] = []
        switch f.host {
        case .unknown: out.append(.unknownHost)
        case .differentKey(let name, _): out.append(.differentKey(name))
        case .trusted(let name):
            // Without a memory of this key, the card has a gray row in its place.
            if !f.namesHostKey, f.pin?.namedHostKey == true { out.append(.hostKeyNotNamed(name)) }
        }
        if case .unknown = f.host, let file = f.unreadKnownHosts { out.append(.knownHostsNotRead(file)) }
        if f.forwarded { out.append(.forwardedAgent) }
        if !HostName.isPlainUser(f.account) { out.append(.unusualUser(f.account)) }
        if f.service != "ssh-connection" { out.append(.service(f.service)) }
        if let extra = f.extra { out.append(.extraText(extra, user: f.account)) }
        return out
    }

    private static func git(_ f: GitFacts) -> [Notice] {
        var out: [Notice] = []
        if f.isRelease { out.append(.release) }
        if f.subjectIsBlank { out.append(.blankSubject) }
        let lead = f.tag?.name ?? f.subject
        if CutText(lead, max: CutText.subjectMax).isCut {
            let n = lead.unicodeScalars.count
            out.append(f.tag == nil ? .longSubject(n) : .longTagName(n))
        }
        for (label, name) in [(f.tag == nil ? "Author" : "Tagger", f.author), ("Committer", f.otherCommitter)] {
            if let name, CutText(name).isCut { out.append(.longPerson(label, name.unicodeScalars.count)) }
        }
        if let t = f.tag, t.objectType != "commit" { out.append(.tagOf(t.objectType)) }
        out += f.unusualFields.prefix(maxFields).map { .field($0.name, count: $0.count) }
        if f.unusualFields.count > maxFields { out.append(.moreFields(f.unusualFields.count - maxFields)) }
        if let c = f.otherCommitter { out.append(.otherCommitter(author: f.author ?? "", committer: c)) }
        if f.strayMarks > 0 { out.append(.strayMarks(f.strayMarks)) }
        if f.files == .mismatch { out.append(.filesDoNotMatch) }
        if f.remoteHidden { out.append(.remoteNotShown) }
        return out
    }
}

extension Review {
    /// True when the PIN of the YubiKey is all that is missing: there is nothing to warn about, to read
    /// first, or to pick. Any other card comes back after the PIN, with its switches and Approve.
    func signsAfterPIN(deniedMinutesAgo: Int?) -> Bool {
        kind != .access && Notice.all(self, deniedMinutesAgo: deniedMinutesAgo).isEmpty
    }

    /// The time that Approve would give: the picked one if the method offers it, else the shortest.
    public func time(picked: Int?) -> Int? {
        picked.flatMap { durations.contains($0) ? $0 : nil } ?? durations.min()
    }

    /// What makes a later request "like this one". Nil when it was not read.
    var likeness: String? {
        switch facts {
        case .login(let f)?: return "login \(relayName) \(f.fingerprint) \(f.account)"
        case .git(let f)?: return "git \(relayName) \(f.contentID)"
        case .access?: return "access \(relayName)"
        case nil: return nil
        }
    }
}

/// The requests that the owner denied on this device in the last 10 minutes.
public struct RecentDenials: Codable, Equatable, Sendable {
    static let kept: TimeInterval = 10 * 60
    /// Likeness, as a hash, to the time of the last denial.
    private var last: [String: Date] = [:]

    public init() {}

    public mutating func add(_ review: Review, at now: Date) {
        last = last.filter { Self.isRecent($0.value, now) }
        if let k = Self.key(review) { last[k] = now }
    }

    /// Whole minutes since the owner denied a request like this one, at least 1. Nil: none.
    public func minutesAgo(_ review: Review, now: Date) -> Int? {
        guard let k = Self.key(review), let t = last[k], Self.isRecent(t, now) else { return nil }
        return max(1, Int(now.timeIntervalSince(t) / 60))
    }

    // A time in the future is from a clock that was set back.
    private static func isRecent(_ t: Date, _ now: Date) -> Bool { (0...kept).contains(now.timeIntervalSince(t)) }
    private static func key(_ r: Review) -> String? { r.likeness.map { Data(SHA256.hash(data: Data($0.utf8))).hex } }
}

/// Counts the requests of each relay in the last 5 minutes. In memory only.
public struct RequestCount: Equatable, Sendable {
    static let window: TimeInterval = 5 * 60
    /// Fewer requests than this are normal.
    static let many = 4
    private var seen: [String: [String: Date]] = [:]

    public init() {}

    /// Counts the request once, and returns its number: 1 for the first in 5 minutes.
    public mutating func number(rk: String, id: String, now: Date) -> Int {
        var s = (seen[rk] ?? [:]).filter { (0...Self.window).contains(now.timeIntervalSince($0.value)) }
        if s[id] == nil { s[id] = now }
        seen[rk] = s
        return s.values.filter { $0 <= s[id]! }.count
    }
}
