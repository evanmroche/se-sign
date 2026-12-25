import Foundation

/// Which program asked for a request, for a person who knows nothing about processes. All of it is
/// from the names of the programs, and a program can give itself any name, so it is a claim.
public struct Origin: Equatable, Codable, Sendable {
    /// The first one started the others.
    public var programs: [Claim]

    public init(_ programs: [Claim]) { self.programs = programs }

    // MARK: Names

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

    // MARK: The program that asked

    /// The program that the card names. `isAgent`: a coding agent that we know, with its usual name.
    public struct Main: Equatable, Sendable {
        public var name: String
        public var isAgent: Bool
    }

    /// A coding agent anywhere, else the first program that is no shell and no helper. Nil: neither.
    public var main: Main? {
        let parts = programs.map { ($0, Self.part($0.text)) }
        for case (_, .agent(let name)?) in parts { return Main(name: name, isAgent: true) }
        return parts.first { $0.1 == nil }.map { Main(name: $0.0.text, isAgent: false) }
    }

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
