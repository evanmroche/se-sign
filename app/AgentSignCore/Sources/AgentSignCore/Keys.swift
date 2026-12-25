import Foundation
import LocalAuthentication
import Security

extension PhoneKey {
    /// The signing keys that exist in the keychain now, the default keys first, then by name.
    /// Each one needs a RequestCheck for its name (`Checks.check(for:)` finds one by kind).
    /// Reads only attributes, so it needs no Face ID.
    public static var signing: [PhoneKey] {
        KeyRules.signingKeys(tags: (try? Keys.allTags()) ?? [], prefix: keyPrefix)
    }
}

public struct KeyError: Error, CustomStringConvertible {
    public let description: String
    /// True when the owner canceled Face ID.
    public var canceled = false
    /// What the owner can do about it, when the cause of a failed signature is known.
    var trouble: SignTrouble?
    init(_ d: String, canceled: Bool = false) {
        description = d
        self.canceled = canceled
    }

    /// For an error of the system. Its plain description also holds its user info, such as a hash
    /// of the enrolled fingers, so it must not reach a card or the log.
    init(system error: Error, canceledText: String? = nil) {
        let e = error as NSError
        canceled = e.domain == LAErrorDomain && [LAError.userCancel.rawValue, LAError.appCancel.rawValue,
                                                 LAError.systemCancel.rawValue].contains(e.code)
        description = canceled ? canceledText ?? e.localizedDescription : e.localizedDescription
    }

    /// For a call of the Security framework that failed. It can fail and set no error.
    init(_ error: Unmanaged<CFError>?, or text: String, canceledText: String? = nil) {
        guard let error else { self.init(text); return }
        self.init(system: error.takeRetainedValue(), canceledText: canceledText)
    }
}

public enum Keys {
    /// "<TEAM>.<AGENT_SIGN_BUNDLE_ID>". The build writes it into each target's Info.plist.
    public static var keychainGroup: String {
        (Bundle.main.object(forInfoDictionaryKey: "AgentSignKeychainGroup") as? String) ?? ""
    }

    /// For tests: replace the keychain calls that can fail.
    static var copyMatching: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemCopyMatching
    static var addItem: (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus = SecItemAdd
    static var updateItem: (CFDictionary, CFDictionary) -> OSStatus = SecItemUpdate
    static var deleteItem: (CFDictionary) -> OSStatus = SecItemDelete
    static var createRandomKey: (CFDictionary, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> SecKey? = SecKeyCreateRandomKey

    /// Makes a new key. It replaces the key with the same name, or refuses to when `replacing` is
    /// false.
    ///
    /// The new key comes first, and then the old one goes, by its own ID. So no passcode, no enrolled
    /// face, or a keychain error leaves the old key as it is. For a moment both have the same tag.
    public static func create(_ k: PhoneKey, replacing: Bool = true) throws {
        finishReplacing(k.raw)
        if let old = try lookUp(k) {
            guard replacing else { throw KeyError("The key \(k.raw) already exists.") }
            guard let oldID = id(of: old) else { throw KeyError("Cannot read the old key \(k.raw).") }
            // If the app ends now, the next start finishes the step.
            Store.replacedKeys[k.raw] = oldID
            let new: SecKey
            do { new = try make(k) } catch {
                Store.replacedKeys[k.raw] = nil
                throw error
            }
            if !delete(k, id: oldID) {
                // The old key stays, so the new one must go.
                Store.replacedKeys[k.raw] = id(of: new)
                finishReplacing(k.raw)
                throw KeyError("The keychain did not delete the old key \(k.raw).")
            }
            Store.replacedKeys[k.raw] = nil
        } else {
            _ = try make(k)
        }
        if k != .transport { Store.noteKeyWorks(k.raw) }
    }

    /// Deletes the second key of a replacement that did not come to its end. Nil: for every key.
    public static func finishReplacing(_ name: String? = nil) {
        for (raw, id) in Store.replacedKeys where name == nil || raw == name {
            guard let k = PhoneKey(name: raw), let ids = try? ids(k) else { continue }
            // The only key with this name is never the one to delete.
            if ids.contains(id), ids.count > 1, !delete(k, id: id) { continue }
            Store.replacedKeys[raw] = nil
        }
    }

    /// The keychain's own ID of a key: the hash of its public key.
    private static func id(of key: SecKey) -> Data? {
        (SecKeyCopyAttributes(key) as? [String: Any])?[kSecAttrApplicationLabel as String] as? Data
    }

    /// The IDs of every key with this name.
    private static func ids(_ k: PhoneKey) throws -> [Data] {
        try rows(k.tag).compactMap { $0[kSecAttrApplicationLabel as String] as? Data }
    }

    private static func make(_ k: PhoneKey) throws -> SecKey {
        var err: Unmanaged<CFError>?
        // Login and git keys: Face ID on every use, and a new enrolment kills them.
        // Transport key: no Face ID, readable after the first unlock, so the service extension
        // can fetch requests while the phone is locked.
        let flags: SecAccessControlCreateFlags = k == .transport ? [.privateKeyUsage] : [.privateKeyUsage, .biometryCurrentSet]
        // Signing keys: usable only while a passcode is set, on this device only. Removing the
        // passcode deletes them, and they are never backed up or synced. The transport key needs
        // "after first unlock" for the service extension, and iOS has no passcode-bound form of that.
        let access = k == .transport ? kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly : kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        guard let ac = SecAccessControlCreateWithFlags(nil, access, flags, &err) else {
            throw KeyError(err, or: "The access rule for the key was not made.")
        }
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecAttrAccessGroup as String: keychainGroup,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: k.tag,
                kSecAttrAccessControl as String: ac,
                kSecAttrAccessGroup as String: keychainGroup,
            ] as [String: Any],
        ]
        guard let key = createRandomKey(attrs as CFDictionary, &err) else {
            throw KeyError(err, or: "The keychain did not make the key.")
        }
        return key
    }

    /// Destroys the key. True when no key with this tag is left.
    @discardableResult
    public static func delete(_ k: PhoneKey) -> Bool { delete(k, id: nil) }

    /// `id`: only the key with this ID.
    private static func delete(_ k: PhoneKey, id: Data?) -> Bool {
        var q: [String: Any] = [kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: k.tag,
                                kSecAttrAccessGroup as String: keychainGroup]
        if let id { q[kSecAttrApplicationLabel as String] = id }
        let status = deleteItem(q as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    /// The application tags of every key in the app's access group. Throws when the keychain cannot be
    /// read, which does not mean that there is no key.
    static func allTags() throws -> [Data] { try rows(nil).compactMap { $0[kSecAttrApplicationTag as String] as? Data } }

    /// Reads only attributes (no key reference, no data), so it needs no Face ID.
    private static func rows(_ tag: Data?) throws -> [[String: Any]] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrAccessGroup as String: keychainGroup,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        if let tag { q[kSecAttrApplicationTag as String] = tag }
        var items: CFTypeRef?
        let status = copyMatching(q as CFDictionary, &items)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = items as? [[String: Any]] else { throw KeyError("Cannot read the keychain (\(status)).") }
        return rows
    }

    /// Every key as it is now. Throws when the keychain cannot be read.
    public static func health() throws -> PhoneKeys {
        let signing = KeyRules.signingKeys(tags: try allTags(), prefix: PhoneKey.keyPrefix)
        let dead = Store.deadKeys(signing.map(\.raw))
        func entry(_ k: PhoneKey) -> PhoneKeys.Entry { .init(key: k, protection: attributes(k).map(protection), isDead: dead.contains(k.raw)) }
        return PhoneKeys(signing: signing.map(entry), transport: exists(.transport) ? entry(.transport) : nil)
    }

    /// Asks for Face ID or the passcode before a step that cannot be undone, such as deleting a
    /// key. Deleting needs no private key, so the Secure Enclave would not ask by itself.
    public static func confirmOwner(reason: String) async throws {
        let ctx = LAContext()
        do {
            guard try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else {
                throw KeyError("The owner check failed.")
            }
        } catch let e as KeyError {
            throw e
        } catch {
            throw KeyError(system: error, canceledText: "Canceled.")
        }
    }

    static func load(_ k: PhoneKey) -> SecKey? { try? lookUp(k) }

    /// The key, or nil when the keychain says that there is none. Throws on any other answer.
    /// `context`: shows the prompt when the key signs, and takes it away with `invalidate()`.
    private static func lookUp(_ k: PhoneKey, context: LAContext? = nil) throws -> SecKey? {
        var q: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag as String: k.tag,
            kSecAttrAccessGroup as String: keychainGroup,
            kSecReturnRef as String: true,
        ]
        if let context { q[kSecUseAuthenticationContext as String] = context }
        var item: CFTypeRef?
        let status = copyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let item else { throw KeyError("Cannot read the keychain (\(status)).") }
        return (item as! SecKey)
    }

    /// False only when the keychain says that there is no such key. A keychain that cannot be
    /// read does not make the key look missing.
    public static func exists(_ k: PhoneKey) -> Bool {
        do { return try lookUp(k) != nil } catch { return true }
    }

    /// "akpu" -> "passcode set, this device only". The code is the first field of the access
    /// control's description, for example "<SecAccessControlRef: akpu;od(...)>".
    static func protectionText(_ ac: Any?) -> String {
        guard let ac else { return "unknown" }
        let d = String(describing: ac)
        guard let r = d.range(of: "SecAccessControlRef: ") else { return "unknown" }
        let code = String(d[r.upperBound...].prefix { $0 != ";" && $0 != ">" })
        let names: [String: String] = [
            "akpu": "passcode set, this device only (no backup)",
            "aku": "when unlocked, this device only (no backup)",
            "cku": "after first unlock, this device only (no backup)",
            "dku": "always, this device only",
            "ak": "when unlocked (CAN SYNC OR BACK UP)",
            "ck": "after first unlock (CAN SYNC OR BACK UP)",
            "dk": "always (CAN SYNC OR BACK UP)",
        ]
        return "\(names[code] ?? "unknown") [\(code)]"
    }

    /// What the keychain itself says about a key. Reading it needs no Face ID.
    private static func attributes(_ k: PhoneKey) -> [String: Any]? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: k.tag,
            kSecAttrAccessGroup as String: keychainGroup,
            kSecReturnAttributes as String: true,
            kSecReturnRef as String: true,
        ]
        var item: CFTypeRef?
        return copyMatching(q as CFDictionary, &item) == errSecSuccess ? item as? [String: Any] : nil
    }

    static func protection(_ attrs: [String: Any]) -> KeyProtection {
        let access = attrs[kSecAttrAccessControl as String].map { String(describing: $0) }
        var err: Unmanaged<CFError>?
        return KeyProtection(
            inEnclave: attrs[kSecAttrTokenID as String] as? String == kSecAttrTokenIDSecureEnclave as String,
            // For a key of the Secure Enclave this call fails.
            canBeCopied: attrs[kSecValueRef as String].map { SecKeyCopyExternalRepresentation($0 as! SecKey, &err) != nil } ?? false,
            canSync: attrs[kSecAttrSynchronizable as String] as? Bool == true || protectionText(attrs[kSecAttrAccessControl as String]).contains("CAN SYNC"),
            needs: access.map { $0.contains("pbioc") ? .faceNow : $0.contains("pbio") ? .anyFace : .nothing },
            made: attrs[kSecAttrCreationDate as String] as? Date)
    }

    /// What the keychain itself reports about a key, so the owner can check it on the phone.
    public static func details(_ k: PhoneKey) -> [(String, String)] {
        guard let attrs = attributes(k) else { return [("Status", "missing")] }
        var out: [(String, String)] = []
        let token = attrs[kSecAttrTokenID as String] as? String
        out.append(("Stored in", token == (kSecAttrTokenIDSecureEnclave as String) ? "Secure Enclave" : "NOT the Secure Enclave (\(token ?? "none"))"))
        if let ref = attrs[kSecValueRef as String] {
            let key = ref as! SecKey
            // The private key must not be exportable. For a Secure Enclave key this call fails.
            var err: Unmanaged<CFError>?
            let exported = SecKeyCopyExternalRepresentation(key, &err) != nil
            out.append(("Private key export", exported ? "POSSIBLE" : "refused"))
        }
        if let ac = attrs[kSecAttrAccessControl as String] {
            let d = String(describing: ac)
            let bio = d.contains("pbioc") ? "Face ID, current enrolment only" : (d.contains("pbio") ? "Face ID" : "none")
            out.append(("Biometry", bio))
            out.append(("Policy", d.replacingOccurrences(of: "<SecAccessControlRef: ", with: "").replacingOccurrences(of: ">", with: "")))
        }
        // The protection class iOS enforces lives in the access control, set at creation. For a
        // Secure Enclave key the plain kSecAttrAccessible attribute reads as a placeholder ("dk").
        out.append(("Accessible", Self.protectionText(attrs[kSecAttrAccessControl as String])))
        if let sync = attrs[kSecAttrSynchronizable as String] as? Bool { out.append(("iCloud Keychain", sync ? "SYNCED" : "not synced")) }
        else { out.append(("iCloud Keychain", "not synced")) }
        out.append(("Access group", (attrs[kSecAttrAccessGroup as String] as? String) ?? "?"))
        return out
    }

    /// The X9.63 public point (65 bytes). Reading it needs no Face ID.
    public static func publicPoint(_ k: PhoneKey) -> Data? {
        guard let priv = load(k), let pub = SecKeyCopyPublicKey(priv) else { return nil }
        return SecKeyCopyExternalRepresentation(pub, nil) as Data?
    }

    public static func publicKeyBlob(_ k: PhoneKey) -> Data? {
        publicPoint(k).map { SSHSignature.p256PublicKeyBlob(x963: $0) }
    }

    /// The `authorized_keys` line, for example "ecdsa-sha2-nistp256 AAAA... iphone-agent-sign-login".
    public static func sshLine(_ k: PhoneKey) -> String? {
        guard let blob = publicKeyBlob(k), let key = try? SSHPublicKey(blob: blob) else { return nil }
        return key.line(comment: k.comment)
    }

    /// The authorized_keys line of every signing key, by name.
    public static func lines() -> [String: String] {
        PhoneKey.signing.reduce(into: [:]) { out, k in out[k.raw] = sshLine(k) }
    }

    public static func fingerprint(_ k: PhoneKey) -> String? {
        publicKeyBlob(k).flatMap { try? SSHPublicKey(blob: $0) }?.fingerprint
    }

    /// Signs with the key. A signing key asks for Face ID, in the prompt of `context`.
    /// Returns the DER ECDSA signature over SHA-256(data).
    public static func signDER(_ k: PhoneKey, _ data: Data, reason: String? = nil, context: LAContext? = nil) throws -> Data {
        if let reason { context?.localizedReason = reason }
        guard let key = try lookUp(k, context: context) else {
            var e = KeyError("The key \(k.raw) is missing. Create it in the app.")
            e.trouble = .keyMissing(k.raw)
            throw e
        }
        var err: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, data as CFData, &err) as Data? else {
            let system = err.map { $0.takeUnretainedValue() as Error as NSError }
            var e = KeyError(err, or: "The key did not sign.", canceledText: "Face ID was canceled.")
            if k != .transport, !e.canceled { e.trouble = system.flatMap { signTrouble($0, biometry: biometryProblem()) } }
            throw e
        }
        return sig
    }

    /// Signs `data` for the relay's client and returns the SSH signature blob.
    public static func sshSign(_ k: PhoneKey, _ data: Data, reason: String? = nil, context: LAContext? = nil) throws -> Data {
        guard k != .transport else { throw KeyError("The transport key does not sign requests") }
        return try SSHSignature.ecdsaP256Blob(der: try signDER(k, data, reason: reason, context: context))
    }

    /// Why Face ID or Touch ID cannot be used now. Nil: it can.
    private static func biometryProblem() -> LAError.Code? {
        var e: NSError?
        guard !LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &e) else { return nil }
        return e.flatMap { LAError.Code(rawValue: $0.code) }
    }

    /// The cause of a failed signature. A key of an older enrolment gives only a general error, so
    /// `biometry` must first say that Face ID itself works. Nil: not known.
    static func signTrouble(_ e: NSError, biometry: LAError.Code?) -> SignTrouble? {
        let own = e.domain == LAErrorDomain ? LAError.Code(rawValue: e.code) : nil
        for code in [own, biometry] {
            switch code {
            case .biometryLockout?: return .lockout
            case .passcodeNotSet?, .biometryNotEnrolled?, .biometryNotAvailable?: return .notSetUp
            default: break
            }
        }
        let refused = e.domain == "CryptoTokenKit" || (e.domain == NSOSStatusErrorDomain && e.code == Int(errSecAuthFailed))
        return refused && biometry == nil ? .keyDead : nil
    }
}

/// Signs the phone's API calls. The app uses the Secure Enclave transport key. Tests use a software key.
public protocol TransportSigner {
    /// The X9.63 public point of the transport key.
    var publicPoint: Data? { get }
    /// A DER ECDSA P-256 SHA-256 signature.
    func sign(_ data: Data) throws -> Data
}

public struct EnclaveTransportSigner: TransportSigner {
    public init() {}
    public var publicPoint: Data? { Keys.publicPoint(.transport) }
    public func sign(_ data: Data) throws -> Data { try Keys.signDER(.transport, data) }
}
