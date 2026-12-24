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
    static let hostbound = "publickey-hostbound-v00@openssh.com"
    /// The longest user name, in characters. Login gateways use long ones ("user:target").
    static let maxUser = 128

    /// The host an ssh command line names: "ssh -o X=1 root@server true" gives "server". Only a
    /// suggestion for the owner's label: the pin itself is the checked host key.
    public static func destination(_ cmdline: String) -> String? {
        let t = cmdline.split(separator: " ").map(String.init)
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
        var d = t[j]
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
            return review.refuse("Not a login request")
        }
        var signedHostKey: Data?
        if method == Self.hostbound {
            guard let hk = try? rd.string() else { return review.refuse("Not a login request") }
            signedHostKey = hk
        }
        guard rd.atEnd else { return review.refuse("Not a login request") }
        // 2. It must log in with the requested key, as ECDSA P-256.
        guard keyBlob == Data(base64Encoded: r.publicKey), alg == "ecdsa-sha2-nistp256" else {
            return review.refuse("Login request names another key")
        }
        // The user name is the client's own text. sshd ignores everything from the first ":" (the
        // authentication style) and still logs in, so only the part before it is the account.
        guard user.unicodeScalars.count <= Self.maxUser, !ShownText.hasHidden(user),
              !user.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\t" }) else {
            return review.refuse("User name is too long or has hidden characters")
        }
        let scalars = user.unicodeScalars
        let colon = scalars.firstIndex(of: ":")
        let account = String(scalars[..<(colon ?? scalars.endIndex)])
        guard !account.unicodeScalars.allSatisfy(\.properties.isWhitespace) else { return review.refuse("Login names no user") }
        // 3. The last session-bind must be for this session.
        guard let bind = r.binds?.last, let bSession = Data(base64Encoded: bind.sessionID),
              let bHost = Data(base64Encoded: bind.hostKey), let bSig = Data(base64Encoded: bind.signature) else {
            return review.refuse("No host binding")
        }
        guard bSession == sessionID else { return review.refuse("Host binding is for another session") }
        // A hostbound login names the server's host key itself. It must be the bound host.
        if let signedHostKey, signedHostKey != bHost { return review.refuse("Login names another host key") }
        // 4. The host's signature over the session ID must verify with its host key.
        // A server can send a host certificate: the plain key inside it is what signs and is pinned.
        guard let (hostKey, isCertificate) = try? SSHPublicKey.hostKey(blob: bHost) else {
            return review.refuse("Host key is of a type Agent Sign cannot check")
        }
        guard hostKey.verify(signatureBlob: bSig, over: sessionID) else {
            return review.refuse("Host signature does not verify")
        }
        let fp = hostKey.fingerprint
        let hostName = c.hostPins[fp]
        review.title = "\(account)\(colon == nil ? "" : ":…")@\(hostName ?? "unknown host")"
        // A trusted host gets one short row; the fingerprint shows only for an unknown host, where
        // the owner must judge it.
        if let hostName {
            review.rows.append(.init("lock.shield.fill", "Host", "\(hostName), trusted key"))
        } else {
            review.rows.append(.init("exclamationmark.shield.fill", "Host", "Unknown host key", .danger))
            review.rows.append(.init("key.horizontal", "Host key", fp, .danger))
            review.unknownHostKey = fp
            if let name = r.caller?.cmdline.flatMap(Self.destination) {
                // ssh itself would warn that the host key changed. No one-tap trust then: the owner
                // can still type the name, because one server can have several host keys.
                if c.hostNameInUse(name) {
                    review.rows.append(.init("exclamationmark.shield.fill", "Host name", "\(name) is already trusted with another key", .danger))
                } else {
                    review.suggestedHostName = name
                }
            }
        }
        if isCertificate {
            review.rows.append(.init("doc.text", "Host certificate", "The server sent one. Agent Sign checked the key in it, not who signed it."))
        }
        // The title can be cut, and ":" can put any text in it, so the account has its own row.
        review.rows.append(.init("person.fill", "User", account))
        if let colon {
            review.rows.append(.init("exclamationmark.triangle.fill", "After the user",
                                     "\(String(scalars[colon...])) (most servers ignore this and log in as \(account))", .warning))
        }
        // Without the host key in the signed login, only the client's session-bind names the host.
        if signedHostKey == nil {
            review.rows.append(.init("exclamationmark.triangle.fill", "Host check",
                                     "The signed login does not name the host key. Normal for servers that do not support it: OpenSSH before 8.9, and some git hosts such as GitLab.com and Bitbucket.", .warning))
        }
        if service != "ssh-connection" {
            review.rows.append(.init("exclamationmark.triangle.fill", "Service", ShownText.clean(service, max: 64), .warning))
        }
        // 5. A forwarded agent anywhere in the chain gets a red warning.
        if r.binds?.contains(where: { $0.forwarding }) == true {
            review.rows.append(.init("arrow.triangle.branch", "Path", "Through a forwarded agent", .danger))
        }
        review.status = .approvable
    }
}
