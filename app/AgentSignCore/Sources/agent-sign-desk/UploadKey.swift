#if os(macOS)
import AgentSignCore
import AgentSignDeskUI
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
    var enclave = Enclave()

    /// What only the real Mac can do. A test gives software keys and an owner of its own.
    struct Enclave {
        /// Makes the key that opens the box in this mode. `data` goes to the disk.
        var make: (PhoneDelivery.Upload) throws -> (data: Data, key: P256.KeyAgreement.PublicKey) = UploadKey.makeWrap
        /// Opens a box with that key. macOS asks the owner, when the key wants it and the context allows it.
        var open: (_ box: Data, _ wrap: Data, LAContext) throws -> Data = { box, wrap, c in
            let k = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: wrap, authenticationContext: c)
            return try UploadKey.open(box, to: k.publicKey) { try k.sharedSecretFromKeyAgreement(with: $0) }
        }
        /// Asks for Touch ID or the login password, and blocks until the owner answers.
        var ask: (_ reason: String) throws -> LAContext = UploadKey.askOwner
    }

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

    /// Seals the text of a .p8 file for the mode, in place of the key that is there. `then` belongs to it:
    /// when any part fails, the old key comes back.
    func save(_ pem: String, mode: PhoneDelivery.Upload, then: () throws -> Void = {}) throws {
        guard UploadKeyForm.isKey(pem) else { throw UpdateError("this is not an App Store Connect key") }
        let wrap = try enclave.make(mode), box = try Self.seal(Data(pem.utf8), to: wrap.key)
        let old = try [sealedURL, wrapURL].map { fm.fileExists(atPath: $0.path) ? try Data(contentsOf: $0) : nil }
        do {
            try write(box, wrap.data)
            try then()
        } catch {
            if let box = old[0], let wrap = old[1] { try? write(box, wrap) } else { try? remove() }
            throw error
        }
    }

    private func write(_ box: Data, _ wrap: Data) throws {
        for (url, data) in [(sealedURL, box), (wrapURL, wrap)] {
            try data.write(to: url, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    static func makeWrap(_ mode: PhoneDelivery.Upload) throws -> (data: Data, key: P256.KeyAgreement.PublicKey) {
        guard SecureEnclave.isAvailable else { throw UpdateError("this Mac has no Secure Enclave") }
        var err: Unmanaged<CFError>?
        let flags: SecAccessControlCreateFlags = mode == .auto ? [.privateKeyUsage] : [.privateKeyUsage, .userPresence]
        guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &err) else {
            // The Security framework can fail and set no error.
            if let err { throw err.takeRetainedValue() as Error }
            throw UpdateError("the access rule for the upload key was not made")
        }
        let k = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: ac)
        return (k.dataRepresentation, k.publicKey)
    }

    /// Opens the key. `reason`: the text of the Touch ID prompt. nil: no prompt may show, so only a
    /// key of the mode `auto` opens. It blocks until the owner answers.
    func open(_ reason: String?) throws -> String {
        let c = LAContext()
        if let reason { c.localizedReason = reason } else { c.interactionNotAllowed = true }
        return try open(c)
    }

    private func open(_ c: LAContext) throws -> String {
        String(decoding: try enclave.open(Data(contentsOf: sealedURL), Data(contentsOf: wrapURL), c), as: UTF8.self)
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

    /// Adds a key. Each upload then needs Touch ID.
    func add(_ pem: String, id: String, issuer: String) throws {
        if let why = UploadKeyForm(pem: pem, keyID: id, issuer: issuer).problem { throw UpdateError(why.text) }
        var d = PhoneDelivery.load(dir)
        // `d.save` would fail too, but only after the new key is there.
        guard d.readable else { throw PhoneDelivery.damaged }
        (d.upload, d.keyID, d.issuer, d.consent) = (.ask, id, issuer, 0)
        try save(pem, mode: .ask) { try d.save(dir) }
    }

    /// The owner has read `SendAloneSheet` and turned the switch on. Touch ID comes first, always: a key
    /// that is already open to this Mac would not ask. Only then the key is sealed for the mode `auto`,
    /// and the consent is saved. When any step fails, the old key and the mode `ask` stay.
    func sendAlone(now: Date) throws {
        var d = PhoneDelivery.load(dir)
        guard d.readable else { throw PhoneDelivery.damaged }
        guard exists, d.upload != .off else { throw UpdateError("there is no upload key") }
        let pem = try open(enclave.ask("send new versions to TestFlight without asking"))
        (d.upload, d.consent, d.consentText) = (.auto, Int(now.timeIntervalSince1970), PhoneDelivery.consentText)
        try save(pem, mode: .auto) { try d.save(dir) }
    }

    /// Turns that off, with no question. The consent goes first, so nothing is sent any more, also when
    /// the key cannot be sealed again.
    func askAgain() throws {
        var d = PhoneDelivery.load(dir)
        guard d.readable else { throw PhoneDelivery.damaged }
        (d.upload, d.consent) = (exists ? .ask : .off, 0)
        try d.save(dir)
        if exists { try save(open(nil), mode: .ask) }
    }

    static func askOwner(_ reason: String) throws -> LAContext {
        let c = LAContext(), done = DispatchSemaphore(value: 0)
        var failure: Error?
        c.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, e in
            if !ok { failure = e ?? UpdateError("nobody confirmed it") }
            done.signal()
        }
        done.wait()
        if let failure { throw failure }
        return c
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
