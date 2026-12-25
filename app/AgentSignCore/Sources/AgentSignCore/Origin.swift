import Foundation

/// Which program asked for a request, for a person who knows nothing about processes. All of it is
/// from the names of the programs, and a program can give itself any name, so it is a claim.
public struct Origin: Equatable, Codable, Sendable {
    public enum Main: Equatable, Sendable {
        /// `agent`: the usual name of a coding agent that we know.
        case program(Claim, agent: String?)
        /// Only shells and helpers. `inShell`: at least one of them is a shell.
        case person(inShell: Bool)
        case notKnown
    }

    public var kind: RequestKind
    /// The first one started the others.
    public var programs: [Claim]
    public var relay: String

    public init(_ programs: [Claim], for kind: RequestKind, relay: String) {
        self.programs = programs
        self.kind = kind
        self.relay = relay
    }

    // MARK: Names

    /// The most characters of a name on one row.
    static let maxName = 24

    /// The usual names of the coding agents. The name of the program must be one of these exactly.
    private static let agents = ["claude": "Claude Code", "codex": "Codex", "gemini": "Gemini CLI", "cursor-agent": "Cursor", "aider": "Aider",
                                 "opencode": "OpenCode", "goose": "Goose", "amp": "Amp", "copilot": "GitHub Copilot", "pi": "Pi"]
    private static let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ash", "ksh", "mksh", "csh", "tcsh", "nu", "pwsh"]
    private static let helpers = ["agent-sign", "agent-sign-git", "agent-sign-unlock", "agent-sign-lock", "agent-sign-session", "agent-sign-update", "agent-sign-mac"]
    private static let others = ["systemd": "system", "init": "system", "launchd": "system", "sshd": "SSH server", "sshd-session": "SSH server",
                                 "sshd-auth": "SSH server", "login": "login", "tmux": "terminal", "screen": "terminal",
                                 "sudo": "", "env": "", "timeout": "", "xargs": ""]

    /// What a program is.
    private enum Part: Equatable {
        case agent(String), shell, git, ssh, gitHelper, helper, other(String)
    }

    /// Nil for a program that we do not know. The whole name must fit: "Claude" in a longer name says nothing.
    private static func part(_ name: String) -> Part? {
        var n = name.lowercased()
        // A login shell has a dash before its name, and tmux names its server "tmux: server".
        if n.hasPrefix("-") { n.removeFirst() }
        if n.hasPrefix("tmux: ") { n = "tmux" }
        if let a = agents[n] { return .agent(a) }
        if shells.contains(n) { return .shell }
        if n == "git" || n.hasPrefix("git-remote-") { return .git }
        if n == "ssh" { return .ssh }
        if n == "agent-sign-git" { return .gitHelper }
        // Linux keeps 15 characters of a name, and macOS 16.
        if helpers.contains(where: { $0 == n || $0.prefix(15) == n || $0.prefix(16) == n }) { return .helper }
        return others[n].map(Part.other)
    }

    /// Cut in the middle: a name often ends in what tells it from another one.
    static func short(_ name: String) -> String {
        guard name.count > maxName else { return name }
        let half = (maxName - 1) / 2
        return "\(name.prefix(maxName - 1 - half))…\(name.suffix(half))"
    }

    // MARK: The program that asked

    /// A coding agent anywhere, else the first program that is no shell and no helper.
    public static func of(_ programs: [Claim]) -> Main {
        if programs.isEmpty { return .notKnown }
        let parts = programs.map { ($0, part($0.text)) }
        for case (let p, .agent(let name)?) in parts { return .program(p, agent: name) }
        if let p = parts.first(where: { $0.1 == nil })?.0 { return .program(p, agent: nil) }
        return .person(inShell: parts.contains { $0.1 == .shell })
    }

    public var main: Main { Self.of(programs) }

    /// "Claude Code". `whole`: a long name is not cut.
    public func name(whole: Bool) -> String {
        switch main {
        case .program(let p, let agent): return agent ?? (whole ? p.text : Self.short(p.text))
        case .person(let inShell): return inShell ? "A person or script in a shell" : "A person or script"
        case .notKnown: return "Not known"
        }
    }

    /// "used git to make this commit".
    public var did: String {
        let parts = programs.map { Self.part($0.text) }
        let git = parts.contains(.git) || parts.contains(.gitHelper)
        switch kind {
        case _ where programs.isEmpty: return "\(relay) did not say which program asked."
        case .commit: return git ? "used git to make this commit" : "asked to sign this commit"
        case .tag: return git ? "used git to make this tag" : "asked to sign this tag"
        case .login: return parts.contains(.ssh) ? "used ssh to log in" : "asked to log in"
        case .access: return "asked for SSH access"
        case .unknown: return "sent this request"
        }
    }

    /// True when a row does not show the whole name.
    var isCut: Bool { name(whole: false) != name(whole: true) }

    /// For VoiceOver, after "Reported:".
    var spoken: String {
        let name = name(whole: true)
        switch main {
        case .program: return "started by \(name), which \(did)."
        case .person: return "started by \(name.prefix(1).lowercased() + name.dropFirst()), which \(did)."
        case .notKnown: return did
        }
    }

    /// For a copy and an export: "Claude Code (claude, bash, git, agent-sign-git)".
    var text: String { programs.isEmpty ? name(whole: true) : "\(name(whole: true)) (\(programs.map(\.text).joined(separator: ", ")))" }

    // MARK: The steps

    /// The label of the row with every program.
    static let steps = "Steps"

    /// What a program is, in gray after its name. Nil when we do not know it, or its name says it.
    static func note(_ name: String) -> String? {
        switch part(name) {
        case .agent?: return "coding agent"
        case .shell?: return "shell"
        case .gitHelper?: return "Agent Sign’s helper for git"
        case .helper?: return "Agent Sign"
        case .other(let s)?: return s.isEmpty || s == name.lowercased() ? nil : s
        case .git?, .ssh?, nil: return nil
        }
    }

    /// "Step 2, bash, shell".
    static func spokenStep(_ i: Int, _ name: String) -> String {
        ["Step \(i + 1)", name, note(name)].compactMap { $0 }.joined(separator: ", ")
    }
}
