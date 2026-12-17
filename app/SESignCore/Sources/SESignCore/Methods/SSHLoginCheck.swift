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
        let ok = !d.isEmpty && d.count <= 40 && d.allSatisfy { $0.isLetter || $0.isNumber || ".-_".contains($0) }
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
        // 3. The last session-bind must be for this session.
        guard let bind = r.binds?.last, let bSession = Data(base64Encoded: bind.sessionID),
              let bHost = Data(base64Encoded: bind.hostKey), let bSig = Data(base64Encoded: bind.signature) else {
            return review.refuse("No host binding")
        }
        guard bSession == sessionID else { return review.refuse("Host binding is for another session") }
        // A hostbound login names the server's host key itself. It must be the bound host.
        if let signedHostKey, signedHostKey != bHost { return review.refuse("Login names another host key") }
        // 4. The host's signature over the session ID must verify with its host key.
        guard let hostKey = try? SSHPublicKey(blob: bHost), hostKey.verify(signatureBlob: bSig, over: sessionID) else {
            return review.refuse("Host signature does not verify")
        }
        let fp = hostKey.fingerprint
        let hostName = c.hostPins[fp]
        review.title = "\(user)@\(hostName ?? "unknown host")"
        // The title already says user@host. A trusted host gets one short row; the fingerprint
        // shows only for an unknown host, where the owner must judge it.
        if let hostName {
            review.rows.append(.init("lock.shield.fill", "Host", "\(hostName), trusted key"))
        } else {
            review.rows.append(.init("exclamationmark.shield.fill", "Host", "Unknown host key", .danger))
            review.rows.append(.init("key.horizontal", "Host key", fp, .danger))
            review.unknownHostKey = fp
            review.suggestedHostName = r.caller?.cmdline.flatMap(Self.destination)
        }
        if service != "ssh-connection" {
            review.rows.append(.init("exclamationmark.triangle.fill", "Service", service, .warning))
        }
        // 5. A forwarded agent anywhere in the chain gets a red warning.
        if r.binds?.contains(where: { $0.forwarding }) == true {
            review.rows.append(.init("arrow.triangle.branch", "Path", "Through a forwarded agent", .danger))
        }
        review.status = .approvable
    }
}
