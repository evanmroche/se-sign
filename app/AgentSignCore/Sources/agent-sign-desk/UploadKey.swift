#if os(macOS)
import AgentSignCore
import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// The owner's App Store Connect key, sealed on this Mac: only its Secure Enclave can open the file.
/// In the mode `ask`, each opening needs Touch ID or the login password. The key, its tokens, and
/// the issuer never go to the log, to rollout.json, or into an error.
struct UploadKey {
    /// The desk's folder.
    let dir: URL

    private var sealedURL: URL { dir.appendingPathComponent("upload-key.sealed") }
    private var wrapURL: URL { dir.appendingPathComponent("upload-key.wrap") }
    private static let openPrefix = "upload-key.open-"
    private var fm: FileManager { .default }

    var exists: Bool { fm.fileExists(atPath: sealedURL.path) && fm.fileExists(atPath: wrapURL.path) }

    // MARK: The box

    /// Seals `secret`: a new P-256 key, ECDH with `to`, HKDF-SHA256, and AES-GCM.
    static func seal(_ secret: Data, to: P256.KeyAgreement.PublicKey) throws -> Data {
        let once = P256.KeyAgreement.PrivateKey()
        let key = derive(try once.sharedSecretFromKeyAgreement(with: to), once.publicKey, to)
        // `combined` is there for the nonce of 12 bytes, which CryptoKit makes.
        return once.publicKey.x963Representation + (try AES.GCM.seal(secret, using: key).combined!)
    }

    /// Opens a box. `agree`: the ECDH of the private key that belongs to `to`.
    static func open(_ box: Data, to: P256.KeyAgreement.PublicKey, agree: (P256.KeyAgreement.PublicKey) throws -> SharedSecret) throws -> Data {
        let once = try P256.KeyAgreement.PublicKey(x963Representation: box.prefix(65))
        return try AES.GCM.open(AES.GCM.SealedBox(combined: box.dropFirst(65)), using: derive(agree(once), once, to))
    }

    private static func derive(_ s: SharedSecret, _ once: P256.KeyAgreement.PublicKey, _ to: P256.KeyAgreement.PublicKey) -> SymmetricKey {
        s.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(),
                                  sharedInfo: Data("agent-sign-upload-key-v1".utf8) + once.x963Representation + to.x963Representation, outputByteCount: 32)
    }

    // MARK: The files

    /// Seals the text of a .p8 file for the mode, in place of the key that is there.
    func save(_ pem: String, mode: PhoneDelivery.Upload) throws {
        guard (try? P256.Signing.PrivateKey(pemRepresentation: pem)) != nil else { throw UpdateError("this is not an App Store Connect key") }
        guard SecureEnclave.isAvailable else { throw UpdateError("this Mac has no Secure Enclave") }
        var err: Unmanaged<CFError>?
        let flags: SecAccessControlCreateFlags = mode == .auto ? [.privateKeyUsage] : [.privateKeyUsage, .userPresence]
        guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &err) else {
            // The Security framework can fail and set no error.
            if let err { throw err.takeRetainedValue() as Error }
            throw UpdateError("the access rule for the upload key was not made")
        }
        let wrap = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: ac)
        for (url, data) in [(sealedURL, try Self.seal(Data(pem.utf8), to: wrap.publicKey)), (wrapURL, wrap.dataRepresentation)] {
            try data.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    /// Opens the key. `reason`: the text of the Touch ID prompt. nil: no prompt may show, so only a
    /// key of the mode `auto` opens. It blocks until the owner answers.
    func open(_ reason: String?) throws -> String {
        let c = LAContext()
        if let reason { c.localizedReason = reason } else { c.interactionNotAllowed = true }
        let wrap = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: Data(contentsOf: wrapURL), authenticationContext: c)
        let d = try Self.open(Data(contentsOf: sealedURL), to: wrap.publicKey) { try wrap.sharedSecretFromKeyAgreement(with: $0) }
        return String(decoding: d, as: UTF8.self)
    }

    func remove() throws {
        for url in [sealedURL, wrapURL] where fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
    }

    /// Writes the open key where `altool` looks for it, for the time of `body`.
    func withFile<T>(_ pem: String, id: String, _ body: (URL) throws -> T) throws -> T {
        let open = dir.appendingPathComponent(Self.openPrefix + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: open, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: open) }
        guard fm.createFile(atPath: open.appendingPathComponent("AuthKey_\(id).p8").path, contents: Data(pem.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw UpdateError("cannot write the key for the upload")
        }
        return try body(open)
    }

    /// At each start: a desk that stopped during an upload left the open key.
    func clean() {
        for n in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where n.hasPrefix(Self.openPrefix) {
            try? fm.removeItem(at: dir.appendingPathComponent(n))
        }
    }

    // MARK: The owner

    /// App Store Connect gives a key ID of 10 letters and digits, and an issuer ID that is a UUID.
    static func badID(key: String, issuer: String) -> String? {
        if key.range(of: #"\A[A-Z0-9]{10}\z"#, options: .regularExpression) == nil { return "\(key) is not a key ID" }
        return UUID(uuidString: issuer) == nil ? "that is not an issuer ID" : nil
    }

    /// Adds a key. Each upload then needs Touch ID.
    func add(_ pem: String, id: String, issuer: String) throws {
        if let why = Self.badID(key: id, issuer: issuer) { throw UpdateError(why) }
        var d = PhoneDelivery.load(dir)
        // `d.save` would fail too, but only after the new key is there.
        guard d.readable else { throw PhoneDelivery.damaged }
        try save(pem, mode: .ask)
        (d.upload, d.keyID, d.issuer, d.consent) = (.ask, id, issuer, 0)
        try d.save(dir)
    }

    /// Removes the key, and the setting that names it.
    func forget() throws {
        try remove()
        var d = PhoneDelivery.load(dir)
        (d.upload, d.keyID, d.issuer, d.consent) = (.off, "", "", 0)
        try d.save(dir)
    }
}
#endif
