import Foundation

/// What an `ssh` command line asks for, next to the login itself. All of it is a reported detail: a
/// program can write any command line. So it can add a warning, and never take one away.
public struct SSHCommandLine: Equatable, Sendable {
    /// Something that goes on beside the command, or after it.
    public enum Opening: Int, CaseIterable, Sendable {
        /// `-L`, `-R`, `-D`, `-M`, and the `-o` names for them.
        case localTunnel, remoteTunnel, proxy, sharedConnection
    }

    enum Runs: Equatable, Sendable {
        /// A login with no command.
        case nothing
        case command(String)
        /// There is more than one way to read the line, or an option can do more than it says.
        case unclear
    }

    private(set) var runs = Runs.nothing
    private(set) var openings: Set<Opening> = []

    /// Options that change neither what runs nor what the login opens. `-A` gives the server the agent, and
    /// each later use of it is a request of its own.
    private static let plain = Set("1246AaCfgknqTtvxy"), valued = Set("BbceEiIJlmpPo")
    private static let opens: [Character: Opening] = ["L": .localTunnel, "R": .remoteTunnel, "D": .proxy, "M": .sharedConnection]
    /// More options with a value. They make the line unclear, and the value must not pass as the host.
    private static let otherValued = Set("FOQSWw")

    private static let plainNames: Set<String> = [
        "addkeystoagent", "addressfamily", "batchmode", "bindaddress", "bindinterface", "casignaturealgorithms", "challengeresponseauthentication",
        "checkhostip", "ciphers", "compression", "connectionattempts", "connecttimeout", "enableescapecommandline", "escapechar", "exitonforwardfailure",
        "fingerprinthash", "forwardagent", "gssapiauthentication", "hashknownhosts", "hostbasedauthentication", "hostkeyalgorithms", "hostkeyalias",
        "identitiesonly", "identityfile", "ipqos", "kbdinteractiveauthentication", "kexalgorithms", "loglevel", "macs", "nohostauthenticationforlocalhost",
        "numberofpasswordprompts", "passwordauthentication", "port", "preferredauthentications", "proxyjump", "pubkeyacceptedalgorithms",
        "pubkeyacceptedkeytypes", "pubkeyauthentication", "rekeylimit", "requesttty", "requiredrsasize", "serveralivecountmax", "serveraliveinterval",
        "stricthostkeychecking", "tcpkeepalive", "updatehostkeys", "verifyhostkeydns", "visualhostkey", "warnweakcrypto",
    ]
    private static let openNames: [String: Opening] = ["localforward": .localTunnel, "remoteforward": .remoteTunnel, "dynamicforward": .proxy,
                                                       "controlmaster": .sharedConnection]
    /// Names that do nothing with the value "no" or "none".
    private static let mayBeOff: Set<String> = ["controlmaster", "controlpath", "controlpersist", "forwardx11", "forwardx11trusted", "gatewayports",
                                                "localcommand", "permitlocalcommand", "proxycommand", "remotecommand", "tunnel"]

    /// `user`: the account in the signed login. `host`: the owner's name for the server, when it is trusted.
    /// The relay joins the arguments with spaces, so a line can have more than one reading.
    init(_ line: String, user: String, host: String? = nil) {
        // The relay cuts a line at 4096 bytes. The end of a cut command could be the important part.
        var isClear = line.utf8.count < 4095
        let line = isClear ? line : String(decoding: line.utf8.prefix(4096), as: UTF8.self)
        guard line.contains(where: { !$0.isWhitespace }) else { return }
        var rest = line.split(separator: " ", omittingEmptySubsequences: false)[...]
        guard let program = rest.popFirst(), program == "ssh" || program.hasSuffix("/ssh") else { runs = .unclear; return }
        let endsOptions = { rest.prefix { $0.hasPrefix("-") }.contains("--") }()
        // It reads on after an option that it does not know, to find the others.
        isClear = options(&rest, user: user) && isClear
        guard let target = rest.popFirst() else { runs = .unclear; return }
        let name = target.hasPrefix("ssh://") ? target.dropFirst(6) : target
        if !Self.isTarget(target) { isClear = false }
        if let at = name.lastIndex(of: "@"), name[..<at] != user { isClear = false }
        // ssh also takes options after the host.
        if !endsOptions { isClear = options(&rest, user: user) && isClear }
        let command = rest.joined(separator: " ")
        if command.hasPrefix("-") { isClear = false }
        // The host comes later: a value before it had a space, and the start of the command is no command.
        if let host, SSHLoginCheck.destination("ssh \(target)").map({ HostName.same($0, host) }) != true,
           rest.contains(where: { w in SSHLoginCheck.destination("ssh \(w)").map { HostName.same($0, host) } == true }) { isClear = false }
        if !isClear { runs = .unclear } else if command.contains(where: { !$0.isWhitespace }) { runs = .command(command) }
    }

    private static func isTarget(_ s: Substring) -> Bool {
        !s.isEmpty && s.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || ".-_:[]%@/".unicodeScalars.contains($0)) }
    }

    /// Takes the options at the start. False: one of them is not clear.
    private mutating func options(_ rest: inout ArraySlice<Substring>, user: String) -> Bool {
        var isClear = true
        while let word = rest.first, word.hasPrefix("-") {
            rest.removeFirst()
            if word == "--" { return isClear }
            var flags = word.dropFirst()
            if flags.isEmpty { isClear = false }
            while let f = flags.popFirst() {
                if Self.plain.contains(f) { continue }
                if let o = Self.opens[f] {
                    openings.insert(o)
                    isClear = false
                    if f == "M" { continue }
                }
                guard Self.valued.contains(f) || Self.otherValued.contains(f) || Self.opens[f] != nil else { isClear = false; continue }
                guard let value = flags.isEmpty ? rest.popFirst() : flags, !value.isEmpty else { return false }
                if Self.otherValued.contains(f) || (f == "l" && value != user) || (f == "o" && !takes(value, user: user)) { isClear = false }
                break
            }
        }
        return isClear
    }

    /// The value of `-o`. True: it is known, and it does nothing that the owner should know.
    private mutating func takes(_ option: Substring, user: String) -> Bool {
        let parts = option.split(separator: "=", maxSplits: 1), name = parts[0].lowercased()
        let isOff = parts.count == 2 && ["no", "none", "false"].contains(parts[1].lowercased())
        if let o = Self.openNames[name], !isOff { openings.insert(o) }
        guard parts.count == 2 else { return false }
        if name == "user" { return parts[1] == user }
        // Common for a fresh server. Another file could have a space in its name.
        if name.hasSuffix("knownhostsfile") { return parts[1] == "/dev/null" }
        return Self.plainNames.contains(name) || (isOff && Self.mayBeOff.contains(name))
    }
}
