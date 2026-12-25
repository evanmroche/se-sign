import Foundation

/// Text that only the relay vouches for: the repo, the folder, the programs, the command, the host
/// in the command, and the names of other devices. It is cleaned when it is made. A `CheckedRow`,
/// a header, a button and a status take plain text of this device, so the type keeps a claim out.
public struct Claim: Equatable, Hashable, Codable, Sendable {
    /// One line. Hidden characters show as U+FFFD, and runs of spaces as one space.
    public let text: String

    /// Nil when there is nothing to show. `max`: for names, which never need more.
    public init?(_ raw: String?, max: Int? = nil) {
        guard let raw else { return nil }
        let line = ShownText.oneLine(raw)
        guard line.contains(where: { $0 != " " }) else { return nil }
        text = max.map { ShownText.clean(line, max: $0) } ?? line
    }

    /// A file can be changed, so stored text is cleaned again.
    public init(from decoder: Decoder) throws {
        text = ShownText.oneLine(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(text)
    }
}

/// One row under "Reported details".
public struct ClaimRow: Equatable, Codable, Sendable {
    public var label: String
    public var value: Claim
    public var mono: Bool
    /// Only with details on.
    public var detail: Bool
    /// The programs of `Started by`, the first one first. `value` has them as text, for a copy.
    public var chain: [Claim]?

    public init(_ label: String, _ value: Claim, mono: Bool = false, detail: Bool = false, chain: [Claim]? = nil) {
        self.label = label
        self.value = value
        self.mono = mono
        self.detail = detail
        self.chain = chain
    }

    /// The value as the card first draws it.
    public var cut: CutText { CutText(value.text) }
}

/// Who asked, as the relay knows it. The relay signs its answer, and it reads the account from the
/// kernel, so the program that asks cannot change either. This is the only way for a text of the relay
/// into a `CheckedRow`, and only a plain account name passes.
public struct RequestOrigin: Equatable, Sendable {
    public let relay: String
    /// Nil when the relay gave none, or one that is not plain. An odd one is a claim.
    public let account: String?

    /// Use it only for an answer that is signed with the pinned key of `relay`. Nil when the request
    /// names another relay.
    init?(_ r: SignRequest, relay: Relay) {
        guard r.rk == relay.rk else { return nil }
        self.relay = relay.name
        account = r.caller?.user.flatMap { HostName.isPlainUser($0) ? $0 : nil }
    }

    public var text: String { account.map { "\($0) on \(relay)" } ?? relay }
}

/// Everything in a request that nobody but the relay vouches for.
public struct RelayClaims: Equatable, Sendable {
    /// The host that the ssh command names.
    public var host: Claim?
    /// The git remote, when it can be shown.
    public var remote: Claim?
    /// The folder of the program that asked.
    public var directory: Claim?
    /// The program chain, oldest first.
    public var programs: [Claim] = []
    /// An account name that is not plain. `RequestOrigin` has a plain one.
    public var account: Claim?
    public var command: Claim?
    public var others: [Claim] = []

    public init() {}

    /// The longest name of a program, a user or a device.
    static let maxName = 64
    /// The most programs of a chain. A relay sends 5.
    static let maxPrograms = 32

    /// The repo of a commit or tag: the remote, or the folder when there is none to show.
    var repo: Claim? { remote ?? directory }
    /// The folder, when `repo` is the remote.
    var folder: Claim? { remote == nil ? nil : directory }

    init(_ r: SignRequest) {
        host = Claim(r.caller?.cmdline.flatMap(SSHLoginCheck.destination))
        remote = Claim(r.remote.flatMap(GitRemote.display))
        directory = Claim(r.caller?.cwd)
        // The relay sends the newest program first.
        programs = (r.caller?.chain ?? []).prefix(Self.maxPrograms).reversed().compactMap { Claim($0, max: Self.maxName) }
        account = r.caller?.user.flatMap { HostName.isPlainUser($0) ? nil : Claim($0, max: Self.maxName) }
        command = Claim(r.caller?.cmdline)
        others = (r.others ?? []).compactMap { Claim($0, max: Self.maxName) }
    }

    /// "agent, bash, ssh": the text of the chain.
    private var startedBy: Claim? { Claim(programs.map(\.text).joined(separator: ", ")) }

    /// "mac-desk, ipad", at most 4 names.
    var alsoAsked: Claim? {
        let names = others.prefix(4).map(\.text).joined(separator: ", ")
        return Claim(others.count > 4 ? "\(names), and \(others.count - 4) more" : names)
    }

    /// The other devices, only when each has a plain name. Such a name cannot hold a sentence, so
    /// it may stand in a status.
    var plainOthers: String? {
        let names = others.map(\.text)
        guard !names.isEmpty, names.count <= 4, names.allSatisfy(HostName.isValid) else { return nil }
        return names.joined(separator: ", ")
    }

    /// The rows in their order. `showHost`: the host in the command says something new.
    func rows(_ kind: RequestKind, showHost: Bool, details: Bool) -> [ClaimRow] {
        var out: [ClaimRow] = []
        func add(_ label: String, _ c: Claim?, mono: Bool = false, detail: Bool = false) {
            if let c, details || !detail { out.append(.init(label, c, mono: mono, detail: detail)) }
        }
        if showHost { add("Host", host) }
        if kind == .commit || kind == .tag {
            add("Repo", repo)
            add("Folder", folder, detail: true)
        }
        add("Account", account)
        if let startedBy { out.append(.init("Started by", startedBy, chain: programs)) }
        add("Command", command, mono: true, detail: true)
        add("Also asked", alsoAsked)
        return out
    }
}
