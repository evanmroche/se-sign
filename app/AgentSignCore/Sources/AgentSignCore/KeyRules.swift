import Foundation

/// One of the phone's Secure Enclave keys (design: "Keys"). The private keys never leave it.
/// `raw` is the last part of the keychain tag: "<AgentSignKeyPrefix>.<raw>". For a signing key it
/// is also the key name the relay and the checks use ("login", "git-work", "ssh-ca-lab").
///
/// Pure Foundation. The keychain parts (`signing`, create, delete) are in Keys.swift.
public struct PhoneKey: Hashable, Identifiable, CustomStringConvertible {
    public let raw: String

    private init(raw: String) { self.raw = raw }

    public static let login = PhoneKey(raw: "login")
    public static let git = PhoneKey(raw: "git")
    public static let sshCA = PhoneKey(raw: "ssh-ca")
    /// Signs the phone's API calls. Never a signing key, and the owner cannot delete it.
    public static let transport = PhoneKey(raw: "transport")

    /// The signing keys a new phone gets, in the order the app shows them.
    public static let defaults: [PhoneKey] = [.login, .git, .sshCA]

    /// A signing key by name, for any name the phone's rules allow (`KeyNames.phoneKind`).
    /// The key does not have to exist. Nil for "transport" and for names of other devices.
    public init?(name: String) {
        guard KeyNames.phoneKind(name) != nil else { return nil }
        raw = name
    }

    public var id: String { raw }
    public var description: String { raw }

    /// The first part of every key tag. The build writes AGENT_SIGN_KEY_PREFIX (by default the bundle
    /// ID) into each target's Info.plist as AgentSignKeyPrefix. Do not change it after keys exist:
    /// the app then no longer finds them.
    public static var keyPrefix: String {
        (Bundle.main.object(forInfoDictionaryKey: "AgentSignKeyPrefix") as? String) ?? ""
    }

    /// The keychain tag for a prefix, for example "com.example.agentsign.login".
    public func tagString(prefix: String = PhoneKey.keyPrefix) -> String { "\(prefix).\(raw)" }

    var tag: Data { Data(tagString().utf8) }

    /// The key name the relay and the checks use ("login", "git-work"). Nil for the transport key.
    public var name: String? { kind == nil ? nil : raw }

    /// What the key signs. Nil for the transport key.
    public var kind: KeyKind? { KeyNames.phoneKind(raw) }

    /// The label part of the name: "work" for "login-work". Nil when the name has none.
    public var labelPart: String? {
        guard let kind, raw.count > kind.rawValue.count + 1 else { return nil }
        return String(raw.dropFirst(kind.rawValue.count + 1))
    }

    /// The comment on the public key line. The first three keys keep the comments they always had.
    public var comment: String {
        switch raw {
        case "login": return "iphone-agent-sign-login"
        case "git": return "iphone-agent-sign-git"
        case "ssh-ca": return "iphone-agent-sign-ca"
        default: return "iphone-agent-sign-\(raw)"
        }
    }

    public var label: String {
        guard let kind else { return "Transport key" }
        let base: String
        switch kind {
        case .login: base = "SSH login key"
        case .git: base = "Git signing key"
        case .sshCA: base = "SSH access key (certificates)"
        }
        return labelPart.map { "\(base) · \($0)" } ?? base
    }
}

/// The rules for making, listing, and deleting the phone's keys. Pure Foundation, so they are
/// tested on every platform.
public enum KeyRules {
    /// The relay takes at most this many keys from one device (relay: Device.check).
    public static let maxKeys = 16

    /// The signing keys for a list of keychain tags: the tags that start with "<prefix>." and
    /// end in a valid phone key name. The default keys come first, then the rest by name.
    public static func signingKeys(tags: [Data], prefix: String) -> [PhoneKey] {
        let start = prefix + "."
        var names = Set<String>()
        for t in tags {
            guard let s = String(data: t, encoding: .utf8), s.hasPrefix(start) else { continue }
            names.insert(String(s.dropFirst(start.count)))
        }
        return sorted(names.compactMap { PhoneKey(name: $0) })
    }

    /// The default keys first, in their order, then the others by name.
    public static func sorted(_ keys: [PhoneKey]) -> [PhoneKey] {
        keys.sorted { a, b in
            let ia = PhoneKey.defaults.firstIndex(of: a) ?? Int.max
            let ib = PhoneKey.defaults.firstIndex(of: b) ?? Int.max
            return ia != ib ? ia < ib : a.raw < b.raw
        }
    }

    /// What the new-key form shows for a kind and a label.
    public enum NewName: Equatable {
        case ok(String)
        case exists(String)
        case invalid(String)

        public var name: String? {
            if case .ok(let n) = self { return n }
            return nil
        }

        /// The text under the form: the final name, or why the key cannot be made.
        public var text: String {
            switch self {
            case .ok(let n): return "The key's name: \(n)"
            case .exists(let n): return "A key named \(n) already exists. Type a label."
            case .invalid(let why): return why
            }
        }
    }

    /// The name for a new phone key, or the reason there is none.
    public static func newName(kind: KeyKind, label: String, existing: [String]) -> NewName {
        if existing.count >= maxKeys { return .invalid("A relay takes at most \(maxKeys) keys. Delete a key first.") }
        guard let name = KeyNames.make(kind: kind, label: label, prefix: KeyNames.phonePrefix) else {
            return .invalid("The name is too long (at most \(KeyNames.maxLength) characters). Type a shorter label.")
        }
        if existing.contains(name) { return .exists(name) }
        return .ok(name)
    }

    /// Why a key cannot be deleted, or nil when it can.
    /// `signing` holds the names of the signing keys that exist now.
    public static func deleteRefusal(_ key: PhoneKey, signing: [String], pairedRelays: Int) -> String? {
        guard let name = key.name else { return "The transport key cannot be deleted. The relays use it to know this iPhone." }
        guard signing.contains(name) else { return "There is no key named \(name)." }
        if pairedRelays > 0 && signing.count <= 1 {
            return "\(name) is the last signing key, and a relay needs at least one. Unpair the relays instead, or make another key first."
        }
        return nil
    }

    /// True when the app should offer to make the first keys: the transport key is missing, or
    /// there is no signing key at all. One missing key of several is not offered again, so a key
    /// the owner deleted stays deleted.
    public static func needsFirstKeys(transportExists: Bool, signingCount: Int) -> Bool {
        !transportExists || signingCount == 0
    }

    /// One line about a sync of the key set to the relays, or nil when there were no relays.
    public static func syncSummary(failed: [String], total: Int) -> String? {
        guard total > 0 else { return nil }
        if failed.isEmpty { return total == 1 ? "The relay has the new keys." : "All \(total) relays have the new keys." }
        return "Not sent to \(failed.sorted().joined(separator: ", ")). The app tries again on the next refresh."
    }
}
