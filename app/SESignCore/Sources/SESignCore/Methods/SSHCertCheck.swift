import Foundation
import Security

/// Method `ssh-ca`: SSH access for a time the owner picks (design: "Method ssh-ca").
/// The relay sends only the public key to certify. The phone fills every other field, so the
/// VM cannot choose the principal, the time, or the options.
public struct SSHCertCheck: RequestCheck {
    public init() {}
    public let keyName = "ssh-ca"
    public let kindLabel = "SSH ACCESS"
    public let icon = "clock.badge.checkmark"
    public let verb = "SSH access"
    /// 15 minutes, 1 hour, 4 hours, 8 hours. The card selects the first by default.
    public let durations = [15 * 60, 3600, 4 * 3600, 8 * 3600]

    public func check(_ review: inout Review, request r: SignRequest, data: Data, context c: CheckContext) {
        // The data must be a plain public key of a type we certify, never a certificate.
        guard let subject = try? SSHPublicKey(blob: data) else { return review.refuse("Not a public key") }
        guard SSHCertificate.certType(for: subject.type) != nil else {
            return review.refuse("Cannot certify a \(subject.type) key")
        }
        review.title = "SSH access for \(review.relayName)"
        review.rows.append(.init("person.badge.key.fill", "Principal", SSHCertificate.principal(relay: review.relayName), .mono))
        review.rows.append(.init("key.horizontal", "For key", subject.fingerprint, .mono))
        review.rows.append(.init("lock.open.fill", "Grants", "New SSH logins until the time you pick. Hosts end open sessions then."))
        review.status = .approvable
    }

    public func answer(request r: SignRequest, data: Data, relay: Relay, duration: Int?) throws -> Data {
        guard let seconds = duration, durations.contains(seconds) else { throw KeyError("Pick a time first.") }
        guard let ca = Keys.publicKeyBlob(.sshCA) else { throw KeyError("The SSH access key is missing.") }
        let now = UInt64(Date().timeIntervalSince1970)
        let until = now + UInt64(seconds)
        let fields = SSHCertificate.Fields(
            subject: data, caKey: ca, serial: SSHCertificate.randomUInt64(),
            keyID: "se-sign \(relay.name) req=\(r.id) until=\(until)",
            principal: SSHCertificate.principal(relay: relay.name),
            validAfter: now - 60, validBefore: until)
        return try SSHCertificate.build(fields) { tbs in
            try SSHSignature.ecdsaP256Blob(der: try Keys.signDER(.sshCA, tbs))
        }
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
    public static func principal(relay: String) -> String { "se-sign-\(relay)" }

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
