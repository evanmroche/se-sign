import CryptoKit
import Foundation
import Security

/// An SSH public key, parsed from its wire blob. It can verify the signatures the app checks:
/// host keys in `session-bind`, and the phone's own keys in tests.
public struct SSHPublicKey: Equatable {
    public enum Kind: Equatable {
        case ed25519(Data)
        case ecdsa(curve: String, point: Data)
        case rsa(e: Data, n: Data)
    }

    public let type: String
    public let kind: Kind
    public let blob: Data

    public init(blob: Data) throws {
        var r = SSHReader(blob)
        let type = try r.text()
        switch type {
        case "ssh-ed25519":
            let k = try r.string()
            guard k.count == 32 else { throw WireError("bad ed25519 key length") }
            kind = .ed25519(k)
        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            let curve = try r.text()
            guard "ecdsa-sha2-" + curve == type else { throw WireError("ecdsa curve does not match the type") }
            kind = .ecdsa(curve: curve, point: try r.string())
        case "ssh-rsa":
            let e = try r.mpint()
            let n = try r.mpint()
            guard n.count >= 256 else { throw WireError("RSA key shorter than 2048 bits") }
            // OpenSSH's own limit is 16384 bits. A larger key only makes the check slow.
            guard n.count <= 2048, e.count <= 8 else { throw WireError("RSA key too large") }
            kind = .rsa(e: e, n: n)
        default:
            throw WireError("unsupported key type \(ShownText.clean(type, max: 64))")
        }
        guard r.atEnd else { throw WireError("trailing bytes in public key") }
        self.type = type
        self.blob = blob
    }

    /// Parses an `authorized_keys` style line: "type base64 [comment]".
    public init(line: String) throws {
        let parts = line.split(separator: " ")
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) else {
            throw WireError("not a public key line")
        }
        try self.init(blob: blob)
        guard type == parts[0] else { throw WireError("key type does not match the line") }
    }

    /// The plain key of a server's host key blob, which can be a plain key or a host certificate
    /// (PROTOCOL.certkeys). A server with a certificate proves that it holds the plain key inside,
    /// and its pin is that key's fingerprint. This does not check who signed the certificate, its
    /// names, or its dates: the pin decides which host it is.
    public static func hostKey(blob: Data) throws -> (key: SSHPublicKey, isCertificate: Bool) {
        var r = SSHReader(blob)
        let plainType: String, fields: Int
        switch try r.text() {
        case "ssh-ed25519-cert-v01@openssh.com": (plainType, fields) = ("ssh-ed25519", 1)
        case "ecdsa-sha2-nistp256-cert-v01@openssh.com": (plainType, fields) = ("ecdsa-sha2-nistp256", 2)
        case "ecdsa-sha2-nistp384-cert-v01@openssh.com": (plainType, fields) = ("ecdsa-sha2-nistp384", 2)
        case "ecdsa-sha2-nistp521-cert-v01@openssh.com": (plainType, fields) = ("ecdsa-sha2-nistp521", 2)
        case "ssh-rsa-cert-v01@openssh.com": (plainType, fields) = ("ssh-rsa", 2)
        default: return (try SSHPublicKey(blob: blob), false)
        }
        _ = try r.string() // nonce
        var plain = SSHWriter()
        plain.string(plainType)
        for _ in 0..<fields { plain.string(try r.string()) }
        _ = try r.uint64() // serial
        guard try r.uint32() == 2 else { throw WireError("not a host certificate") } // SSH_CERT_TYPE_HOST
        _ = try r.string() // key ID
        _ = try r.string() // principals
        _ = try r.uint64() // valid after
        _ = try r.uint64() // valid before
        // Critical options, extensions, reserved, signature key, signature.
        for _ in 0..<5 { _ = try r.string() }
        guard r.atEnd else { throw WireError("trailing bytes in host certificate") }
        return (try SSHPublicKey(blob: plain.data), true)
    }

    /// "SHA256:<base64 without padding>", as `ssh-keygen -l` prints it.
    public var fingerprint: String {
        "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    public func line(comment: String) -> String {
        "\(type) \(blob.base64EncodedString()) \(comment)"
    }

    /// Verifies an SSH signature blob over `data`. Any parse error or unknown algorithm is false.
    public func verify(signatureBlob: Data, over data: Data) -> Bool {
        guard var r = Optional(SSHReader(signatureBlob)), let alg = try? r.text(),
              let sig = try? r.string(), r.atEnd else { return false }
        switch kind {
        case .ed25519(let k):
            guard alg == "ssh-ed25519", let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: k) else { return false }
            return pub.isValidSignature(sig, for: data)
        case .ecdsa(let curve, let point):
            guard alg == type else { return false }
            var sr = SSHReader(sig)
            guard let rr = try? sr.mpint(), let ss = try? sr.mpint(), sr.atEnd else { return false }
            return Self.verifyECDSA(curve: curve, point: point, r: rr, s: ss, data: data)
        case .rsa(let e, let n):
            let algo: SecKeyAlgorithm
            switch alg {
            case "rsa-sha2-256": algo = .rsaSignatureMessagePKCS1v15SHA256
            case "rsa-sha2-512": algo = .rsaSignatureMessagePKCS1v15SHA512
            default: return false // ssh-rsa (SHA-1) is refused.
            }
            guard let key = Self.rsaKey(e: e, n: n) else { return false }
            return SecKeyVerifySignature(key, algo, data as CFData, sig as CFData, nil)
        }
    }

    private static func verifyECDSA(curve: String, point: Data, r: Data, s: Data, data: Data) -> Bool {
        func pad(_ d: Data, _ n: Int) -> Data? { d.count > n ? nil : Data(repeating: 0, count: n - d.count) + d }
        switch curve {
        case "nistp256":
            guard let pr = pad(r, 32), let ps = pad(s, 32),
                  let k = try? P256.Signing.PublicKey(x963Representation: point),
                  let sig = try? P256.Signing.ECDSASignature(rawRepresentation: pr + ps) else { return false }
            return k.isValidSignature(sig, for: data)
        case "nistp384":
            guard let pr = pad(r, 48), let ps = pad(s, 48),
                  let k = try? P384.Signing.PublicKey(x963Representation: point),
                  let sig = try? P384.Signing.ECDSASignature(rawRepresentation: pr + ps) else { return false }
            return k.isValidSignature(sig, for: data)
        case "nistp521":
            guard let pr = pad(r, 66), let ps = pad(s, 66),
                  let k = try? P521.Signing.PublicKey(x963Representation: point),
                  let sig = try? P521.Signing.ECDSASignature(rawRepresentation: pr + ps) else { return false }
            return k.isValidSignature(sig, for: data)
        default:
            return false
        }
    }

    /// Builds a SecKey from e and n, through a PKCS#1 RSAPublicKey DER.
    private static func rsaKey(e: Data, n: Data) -> SecKey? {
        func derInt(_ d: Data) -> Data {
            var v = [UInt8](d)
            if let f = v.first, f & 0x80 != 0 { v.insert(0, at: 0) }
            if v.isEmpty { v = [0] }
            return Data([0x02]) + derLen(v.count) + Data(v)
        }
        let body = derInt(n) + derInt(e)
        let der = Data([0x30]) + derLen(body.count) + body
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                    kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        return SecKeyCreateWithData(der as CFData, attrs as CFDictionary, nil)
    }

    private static func derLen(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 { bytes.insert(UInt8(v & 0xff), at: 0); v >>= 8 }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }
}

public enum SSHSignature {
    /// Converts a raw P-256 signature (r || s, 64 bytes) to an `ecdsa-sha2-nistp256` signature blob.
    public static func ecdsaP256Blob(raw: Data) -> Data {
        var inner = SSHWriter()
        inner.mpint(raw.prefix(32))
        inner.mpint(raw.suffix(32))
        var w = SSHWriter()
        w.string("ecdsa-sha2-nistp256")
        w.string(inner.data)
        return w.data
    }

    /// Converts a DER ECDSA P-256 signature, as the Secure Enclave returns it, to a signature blob.
    public static func ecdsaP256Blob(der: Data) throws -> Data {
        let sig = try P256.Signing.ECDSASignature(derRepresentation: der)
        return ecdsaP256Blob(raw: sig.rawRepresentation)
    }

    /// The SSH public key blob of a P-256 key, from its X9.63 point.
    public static func p256PublicKeyBlob(x963 point: Data) -> Data {
        var w = SSHWriter()
        w.string("ecdsa-sha2-nistp256")
        w.string("nistp256")
        w.string(point)
        return w.data
    }
}
