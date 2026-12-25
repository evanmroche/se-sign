import Foundation

/// Method `login`: an SSH public-key login, checked against the server's `session-bind`
/// (design: "The checks", SSH login). Any server works: the host is named from the pins.
public struct SSHLoginCheck: RequestCheck {
    /// "login" for the phone's key, "yk-login" for the YubiKey on the desk signer.
    public init(keyName: String = "login") { self.keyName = keyName }
    public let keyName: String
    public let kindLabel = "SSH LOGIN"
    public let icon = "terminal.fill"
    public let verb = "SSH login"
    public let kind = RequestKind.login
    static let hostbound = "publickey-hostbound-v00@openssh.com"
    /// The longest user name, in characters. Login gateways use long ones ("user:target").
    static let maxUser = 128

    /// The host an ssh command line names: "ssh -o X=1 root@server true" gives "server". Only a
    /// suggestion for the owner's label: the pin itself is the checked host key.
    public static func destination(_ cmdline: String) -> String? {
        // Bytes: a relay can send 1 MiB here, and splitting by characters takes seconds.
        let t = cmdline.utf8.split(separator: UInt8(ascii: " ")).map { Substring($0) }
        guard let i = t.firstIndex(where: { $0 == "ssh" || $0.hasSuffix("/ssh") }) else { return nil }
        // ssh options that take a value (ssh(1)).
        let withValue = Set("BbcDEeFIiJLlmOoPpQRSWw")
        var j = i + 1
        while j < t.count, t[j].hasPrefix("-") {
            if t[j] == "--" { j += 1; break }
            let flags = t[j].dropFirst()
            j += (flags.count == 1 && withValue.contains(flags.first!)) ? 2 : 1
        }
        guard j < t.count else { return nil }
        var d = String(t[j])
        if d.hasPrefix("ssh://") { d = String(d.dropFirst(6)) }
        if let at = d.lastIndex(of: "@") { d = String(d[d.index(after: at)...]) }
        if let colon = d.firstIndex(of: ":"), !d.contains("]") { d = String(d[..<colon]) }
        // ASCII only: a letter of another alphabet can look the same as one of a trusted name.
        let ok = !d.isEmpty && d.utf8.count <= 40 && d.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || $0 == "." || $0 == "-" || $0 == "_"
        }
        return ok ? d : nil
    }

    public func check(_ review: inout Review, request r: SignRequest, data: Data, context c: CheckContext) {
        // 1. The data must be a user-auth request for public key auth. OpenSSH 8.9 and later use
        // "publickey-hostbound-v00@openssh.com", which adds the server's host key at the end.
        var rd = SSHReader(data)
        guard let sessionID = try? rd.string(), (try? rd.byte()) == 50, let user = try? rd.text(),
              let service = try? rd.text(), let method = try? rd.text(),
              method == "publickey" || method == Self.hostbound, (try? rd.bool()) == true,
              let alg = try? rd.text(), let keyBlob = try? rd.string() else {
            return review.refuse(.notLogin)
        }
        var signedHostKey: Data?
        if method == Self.hostbound {
            guard let hk = try? rd.string() else { return review.refuse(.notLogin) }
            signedHostKey = hk
        }
        guard rd.atEnd else { return review.refuse(.notLogin) }
        // 2. It must log in with the requested key, as ECDSA P-256.
        guard keyBlob == Data(base64Encoded: r.publicKey), alg == "ecdsa-sha2-nistp256" else {
            return review.refuse(.loginNamesAnotherKey)
        }
        // The user name is the client's own text. sshd ignores everything from the first ":" (the
        // authentication style) and still logs in, so only the part before it is the account.
        guard user.unicodeScalars.count <= Self.maxUser, !ShownText.hasHidden(user),
              !user.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\t" }) else {
            return review.refuse(.userName)
        }
        let scalars = user.unicodeScalars
        let colon = scalars.firstIndex(of: ":")
        let account = String(scalars[..<(colon ?? scalars.endIndex)])
        guard !account.unicodeScalars.allSatisfy(\.properties.isWhitespace) else { return review.refuse(.noUser) }
        // 3. The last session-bind must be for this session.
        guard let bind = r.binds?.last, let bSession = Data(base64Encoded: bind.sessionID),
              let bHost = Data(base64Encoded: bind.hostKey), let bSig = Data(base64Encoded: bind.signature) else {
            return review.refuse(.noHostBinding)
        }
        guard bSession == sessionID else { return review.refuse(.anotherSession) }
        // A hostbound login names the server's host key itself. It must be the bound host.
        if let signedHostKey, signedHostKey != bHost { return review.refuse(.loginNamesAnotherHost) }
        // 4. The host's signature over the session ID must verify with its host key.
        // A server can send a host certificate: the plain key inside it is what signs and is pinned.
        guard let (hostKey, isCertificate) = try? SSHPublicKey.hostKey(blob: bHost) else {
            return review.refuse(.hostKeyType)
        }
        guard hostKey.verify(signatureBlob: bSig, over: sessionID) else {
            return review.refuse(.hostSignature)
        }
        let fp = hostKey.fingerprint
        var host = LoginFacts.Host.unknown
        if let name = c.hostPins[fp] {
            host = .trusted(ShownText.oneLine(name))
        } else {
            review.unknownHostKey = fp
            // The name is the relay's claim. It can only make things worse: ssh itself would warn
            // that the host key changed. The card then shows the name as the owner wrote it.
            if let named = review.claims.host?.text {
                let same = c.hostPins.filter { HostName.same($0.value, named) }
                if let name = same.values.min() {
                    host = .differentKey(name: ShownText.oneLine(name), trusted: same.keys.sorted())
                } else {
                    review.suggestedHostName = named
                }
            }
        }
        if let line = r.caller?.cmdline {
            var named: String?
            if case .trusted(let name) = host { named = name }
            let ssh = SSHCommandLine(line, user: user, host: named)
            review.claims.openings = SSHCommandLine.Opening.allCases.filter(ssh.openings.contains)
            switch ssh.runs {
            case .nothing: break
            case .command(let c): review.claims.runs = RelayClaims.line(c)
            case .unclear: review.claims.runsIsUnclear = true
            }
        }
        review.facts = .login(LoginFacts(
            host: host, fingerprint: fp, account: ShownText.oneLine(account),
            extra: colon.map { ShownText.oneLine(String(scalars[$0...])) },
            service: ShownText.oneLine(service), isCertificate: isCertificate, namesHostKey: signedHostKey != nil,
            // Anywhere in the chain: each hop could have asked.
            forwarded: r.binds?.contains { $0.forwarding } == true,
            pin: c.pinInfo[fp]))
        review.status = .approvable
    }
}
