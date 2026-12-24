import Foundation
import Security

/// Method `ssh-ca`: SSH access for a time the owner picks (design: "Method ssh-ca").
/// The relay sends only the public key to certify. The signer fills every other field, so the
/// VM cannot choose the principal, the time, or the options.
/// `ssh-ca` is the phone's Secure Enclave key. `yk-ca` is a YubiKey PIV key on the desk signer,
/// which builds the same certificate and signs it through the ssh-agent (DeskSigner).
public struct SSHCertCheck: RequestCheck {
    public init(keyName: String = "ssh-ca") { self.keyName = keyName }
    public let keyName: String
    public let kindLabel = "SSH ACCESS"
    public let icon = "clock.badge.checkmark"
    public let verb = "SSH access"
    /// The times on the card. The card selects the first by default. The desk adds "One time"
    /// first: a certificate for logins in the next 2 minutes (see `oneTime`).
    public var durations: [Int] {
        // The phone's CA keys ("ssh-ca", "ssh-ca-<label>") have no "One time".
        KeyNames.phoneKind(keyName) == .sshCA ? [15 * 60, 3600, 4 * 3600, 8 * 3600] : [Self.oneTime, 15 * 60, 3600, 4 * 3600, 8 * 3600]
    }
    /// "One time": a certificate that lets logins start in the next 2 minutes (the YubiKey touch,
    /// the relay round trip, and clock skew come out of that time). sshd has no single-use rule,
    /// so the certificate itself allows more than one login. Its key ID ends in " once", which
    /// tells the host's session cap to apply its own limit for one-time logins, not the
    /// certificate's end time.
    public static let oneTime = 120

    public func check(_ review: inout Review, request r: SignRequest, data: Data, context c: CheckContext) {
        // The data must be a plain public key of a type we certify, never a certificate.
        guard let subject = try? SSHPublicKey(blob: data) else { return review.refuse("Not a public key") }
        guard SSHCertificate.certType(for: subject.type) != nil else {
            return review.refuse("Cannot certify a \(subject.type) key")
        }
        // The certificate gets the name from the pairing, and the relay takes only its own current
        // name. Say so here, not after the owner approved.
        guard r.relay == review.relayName else {
            return review.refuse("The relay was renamed to \(ShownText.clean(r.relay, max: 64)). Pair it again")
        }
        review.title = "SSH access for \(review.relayName)"
        // Only what the certificate itself allows. How long a session stays open is up to the server.
        var allows = "New SSH logins until the time ends"
        if durations.contains(Self.oneTime) {
            allows += ". One time: new SSH logins for \(Self.oneTime / 60) minutes. The server's session cap decides how long they stay open."
        }
        review.rows.append(.init("lock.open.fill", "Allows", allows))
        review.rows.append(.init("key.horizontal", "Certified key", subject.fingerprint, .mono))
        review.rows.append(.init("person.fill", "Principal", SSHCertificate.principal(relay: review.relayName)))
        review.status = .approvable
    }

    public func answer(request r: SignRequest, data: Data, relay: Relay, duration: Int?) throws -> Data {
        guard let key = PhoneKey(name: keyName), let ca = Keys.publicKeyBlob(key) else {
            throw KeyError("The SSH access key \(keyName) is missing.")
        }
        return try certificate(request: r, data: data, relayName: relay.name, duration: duration, caKey: ca) { tbs in
            try SSHSignature.ecdsaP256Blob(der: try Keys.signDER(key, tbs))
        }
    }

    /// Builds the certificate for `duration` seconds. `sign` returns an SSH signature blob over
    /// the bytes it gets, made with the CA key `caKey`.
    public func certificate(request r: SignRequest, data: Data, relayName: String, duration: Int?, caKey: Data,
                            sign: (Data) throws -> Data) throws -> Data {
        guard let seconds = duration, durations.contains(seconds) else { throw KeyError("Pick a time first.") }
        guard r.hasValidID else { throw KeyError("The request ID is not valid.") }
        let now = UInt64(Date().timeIntervalSince1970)
        let until = now + UInt64(seconds)
        let fields = SSHCertificate.Fields(
            subject: data, caKey: caKey, serial: SSHCertificate.randomUInt64(),
            keyID: "agent-sign \(relayName) req=\(r.id) until=\(until)" + (seconds == Self.oneTime ? " once" : ""),
            principal: SSHCertificate.principal(relay: relayName),
            validAfter: now - 150, validBefore: until)
        return try SSHCertificate.build(fields, sign: sign)
    }
}

/// An OpenSSH user certificate (PROTOCOL.certkeys).
public enum SSHCertificate {
    public struct Fields {
        public var subject: Data
        public var caKey: Data
        public var serial: UInt64
        public var keyID: String
        public var principal: String
        public var validAfter: UInt64
        public var validBefore: UInt64
        public var nonce: Data = randomBytes(32)

        public init(subject: Data, caKey: Data, serial: UInt64, keyID: String, principal: String,
                    validAfter: UInt64, validBefore: UInt64) {
            self.subject = subject
            self.caKey = caKey
            self.serial = serial
            self.keyID = keyID
            self.principal = principal
            self.validAfter = validAfter
            self.validBefore = validBefore
        }
    }

    /// The principal is fixed by the relay's pinned name, never sent by the relay.
    public static func principal(relay: String) -> String { "agent-sign-\(relay)" }

    public static func certType(for keyType: String) -> String? {
        switch keyType {
        case "ssh-ed25519": return "ssh-ed25519-cert-v01@openssh.com"
        case "ecdsa-sha2-nistp256": return "ecdsa-sha2-nistp256-cert-v01@openssh.com"
        default: return nil
        }
    }

    /// Builds the certificate. `sign` gets the bytes to sign and returns an SSH signature blob.
    public static func build(_ f: Fields, sign: (Data) throws -> Data) throws -> Data {
        let subject = try SSHPublicKey(blob: f.subject)
        guard let type = certType(for: subject.type) else { throw WireError("cannot certify \(subject.type)") }
        var w = SSHWriter()
        w.string(type)
        w.string(f.nonce)
        switch subject.kind {
        case .ed25519(let pk):
            w.string(pk)
        case .ecdsa(let curve, let point):
            w.string(curve)
            w.string(point)
        case .rsa:
            throw WireError("cannot certify RSA keys")
        }
        w.uint64(f.serial)
        w.uint32(1) // SSH_CERT_TYPE_USER
        w.string(f.keyID)
        var principals = SSHWriter()
        principals.string(f.principal)
        w.string(principals.data)
        w.uint64(f.validAfter)
        w.uint64(f.validBefore)
        w.string(Data()) // critical options: none
        var ext = SSHWriter()
        ext.string("permit-pty")
        ext.string(Data())
        w.string(ext.data)
        w.string(Data()) // reserved
        w.string(f.caKey)
        let tbs = w.data
        var out = SSHWriter()
        out.raw(tbs)
        out.string(try sign(tbs))
        return out.data
    }

    public static func randomBytes(_ n: Int) -> Data {
        var d = Data(count: n)
        _ = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
        return d
    }

    public static func randomUInt64() -> UInt64 {
        randomBytes(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }
}
