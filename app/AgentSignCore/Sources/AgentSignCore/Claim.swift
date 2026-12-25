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
    /// The gray line under the value.
    public var second: Claim?
    /// The programs of the row `Steps`. `value` has them as text, for a copy.
    public var steps: Origin?

    public init(_ label: String, _ value: Claim, second: Claim? = nil, mono: Bool = false, detail: Bool = false, steps: Origin? = nil) {
        self.label = label
        self.value = value
        self.second = second
        self.mono = mono
        self.detail = detail
        self.steps = steps
    }

    /// The label of the command that a login runs on the server. A long one folds by its drawn lines.
    static let command = "Command"
    var isCommand: Bool { mono && label == Self.command && !detail }

    /// The program that asked, if it says something. `folder`: where it works.
    public static func agent(_ o: Origin, folder: Claim? = nil) -> ClaimRow? {
        o.main.flatMap { m in Claim(m.name).map { ClaimRow(m.isAgent ? "Agent" : "Program", $0, second: folder) } }
    }

    /// Every program, only with details on.
    public static func steps(_ o: Origin) -> ClaimRow? {
        Claim(o.programs.map(\.text).joined(separator: ", ")).map { ClaimRow(Origin.steps, $0, detail: true, steps: o) }
    }

    /// For a copy and an export.
    public var text: String { second.map { "\(value.text), \($0.text)" } ?? value.text }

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
    /// The whole command line of the program that asked.
    public var command: Claim?
    /// The command that a login runs on the server.
    public var runs: Claim?
    /// The ssh command line cannot be read in one way only, or it asks for more than a command.
    public var runsIsUnclear = false
    /// What the login opens beside the command.
    var openings: [SSHCommandLine.Opening] = []
    /// "/home/ops", when the account is a plain name.
    private var homes: [String] = []
    public var others: [Claim] = []

    public init() {}

    /// The longest name of a program, a user or a device.
    static let maxName = 64
    /// The most programs of a chain. A relay sends 9.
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
        command = r.caller?.cmdline.flatMap(Self.line)
        others = (r.others ?? []).compactMap { Claim($0, max: Self.maxName) }
        if let user = r.caller?.user, HostName.isPlainUser(user) {
            homes = user == "root" ? ["/root", "/var/root"] : ["/home/\(user)", "/Users/\(user)"]
        }
    }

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

    /// A command on one line. A line break ends a command in a shell, so it must not look like a space.
    static func line(_ command: String) -> Claim? {
        Claim(command.trimmingCharacters(in: .newlines).replacingOccurrences(of: "\n", with: " ↵ "))
    }

    /// The folder in short, "~/widgets". Nil when it says nothing: the home folder, or the name that `Repo` shows.
    private func shortFolder(_ kind: RequestKind) -> Claim? {
        guard var path = directory?.text, path != "/" else { return nil }
        if kind == .commit || kind == .tag {
            guard let remote, Self.last(remote.text) != Self.last(path) else { return nil }
        }
        if homes.contains(path) { return nil }
        if let home = homes.first(where: { path.hasPrefix($0 + "/") }) { path = "~" + path.dropFirst(home.count) }
        return Claim(path)
    }

    private static func last(_ path: String) -> Substring? { path.split(separator: "/").last }

    /// The rows in their order, the same on both devices. `showHost`: the host in the command says something new.
    func rows(_ kind: RequestKind, showHost: Bool, details: Bool) -> [ClaimRow] {
        var out: [ClaimRow] = []
        func add(_ label: String, _ c: Claim?, mono: Bool = false, detail: Bool = false) {
            if let c { out.append(.init(label, c, mono: mono, detail: detail)) }
        }
        let isGit = kind == .commit || kind == .tag, origin = Origin(programs)
        if kind == .login {
            // A line that can be read in two ways shows as it is.
            add(ClaimRow.command, runsIsUnclear ? command : runs, mono: true)
        }
        if isGit { add("Repo", repo) }
        if let row = ClaimRow.agent(origin, folder: shortFolder(kind)) { out.append(row) }
        if showHost { add("Host", host) }
        add("Account", account)
        add("Also asked", alsoAsked)
        if isGit { add("Folder", folder, detail: true) }
        if let row = ClaimRow.steps(origin) { out.append(row) }
        // In a login, the other one is the command on the server.
        if kind != .login { add(ClaimRow.command, command, mono: true, detail: true) } else if !runsIsUnclear { add("ssh line", command, mono: true, detail: true) }
        return out.filter { details || !$0.detail }
    }
}
