import Foundation

/// One of the phone's Secure Enclave keys (design: "Keys"). The private keys never leave it.
/// `raw` is the last part of the keychain tag: "<AgentSignKeyPrefix>.<raw>". For a signing key it
/// is also the key name the relay and the checks use ("login", "git-work", "ssh-ca-lab").
///
/// Pure Foundation. The keychain parts (`signing`, create, delete) are in Keys.swift.
public struct PhoneKey: Hashable, Identifiable, CustomStringConvertible, Sendable {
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
        guard let kind else { return "Connection key" }
        let base: String
        switch kind {
        case .login: base = "SSH login key"
        case .git: base = "Git signing key"
        case .sshCA: base = "SSH access key"
        }
        return labelPart.map { "\(base), \($0)" } ?? base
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
        /// The kind's plain name is in use. Not an error until the owner taps the button.
        case needsLabel(String)
        case exists(String)
        case tooLong, badCharacters, full

        public var name: String? {
            if case .ok(let n) = self { return n }
            return nil
        }

        /// The text under the field: the final name, or why the key cannot be made.
        public var text: String {
            switch self {
            case .ok(let n): return "Name: \(n)"
            case .needsLabel(let n): return "You have a key named \(n) already, so this one needs a label."
            case .exists(let n): return "You already have a key named \(n)."
            case .tooLong: return "Too long. A name has at most \(KeyNames.maxLength) characters."
            case .badCharacters: return "Use a to z, 0 to 9 and - only."
            case .full: return "A relay takes at most \(maxKeys) keys. Delete one first."
            }
        }
    }

    /// The name for a new key, or the reason there is none. `prefix`: the device, as in `KeyNames.make`.
    public static func newName(kind: KeyKind, label: String, existing: [String], prefix: String = KeyNames.phonePrefix) -> NewName {
        if existing.count >= maxKeys { return .full }
        let hasLabel = !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasLabel, KeyNames.slug(label).isEmpty { return .badCharacters }
        guard let name = KeyNames.make(kind: kind, label: label, prefix: prefix) else { return .tooLong }
        if existing.contains(name) { return hasLabel ? .exists(name) : .needsLabel(name) }
        return .ok(name)
    }

    /// Why a key cannot be deleted, or nil when it can.
    /// `signing`: the names of the signing keys that exist now. `relays`: the names of the paired relays.
    public static func deleteRefusal(_ key: PhoneKey, signing: [String], relays: [String]) -> String? {
        guard let name = key.name else { return "The connection key cannot be deleted. The relays use it to know this iPhone." }
        guard signing.contains(name) else { return "There is no key named \(name)." }
        return signing.count <= 1 ? lastKey(relays: relays) : nil
    }

    /// Why the last key cannot go. Nil: there is no relay that needs it.
    public static func lastKey(relays: [String]) -> String? {
        guard let first = relays.first else { return nil }
        return relays.count == 1
            ? "This is your last key, and \(first) needs at least one. Remove the relay first, or make another key."
            : "This is your last key, and your relays need at least one. Remove the relays first, or make another key."
    }

    /// What a delete does.
    public static func deleteText(relays: [String]) -> String {
        "Servers that trust this key stop accepting it. Nobody can make the same key again."
            + (relays.isEmpty ? "" : " \(PhoneText.list(relays)) \(relays.count == 1 ? "gets" : "get") the new key list.")
    }

    /// The word that the owner types before all keys are replaced.
    public static let replaceWord = "replace"

    /// True when the app should offer to make the first keys: the transport key is missing, or
    /// there is no signing key at all. One missing key of several is not offered again, so a key
    /// the owner deleted stays deleted.
    public static func needsFirstKeys(transportExists: Bool, signingCount: Int) -> Bool {
        !transportExists || signingCount == 0
    }

    /// Replaces each key by itself, so one that fails leaves the others alone.
    public static func replace(_ keys: [PhoneKey], with create: (PhoneKey) throws -> Void) -> Replacement {
        var out = Replacement()
        for k in keys {
            do {
                try create(k)
                out.replaced.append(k.raw)
            } catch {
                out.failed.append(.init(key: k, reason: "\(error)"))
            }
        }
        return out
    }

    /// What became of each key.
    public struct Replacement: Equatable, Sendable {
        public struct Failure: Equatable, Sendable {
            public var key: PhoneKey
            public var reason: String
            /// Face ID was set up again before, so the old key does not work either.
            public var wasDead = false

            public init(key: PhoneKey, reason: String, wasDead: Bool = false) {
                self.key = key
                self.reason = reason
                self.wasDead = wasDead
            }
        }

        public var replaced: [String]
        /// The keys for `Try again`.
        public var failed: [Failure]

        public init(replaced: [String] = [], failed: [Failure] = []) {
            self.replaced = replaced
            self.failed = failed
        }

        public var words: Words {
            guard !failed.isEmpty else { return Words(.ok, "New keys made", "Install the new public keys on your servers and on GitHub.") }
            var text = replaced.isEmpty ? [] : ["\(PhoneText.list(replaced)) replaced."]
            for f in failed {
                text.append("\(f.key.raw) was not: \(PhoneText.sentence(ShownText.oneLine(f.reason)))")
                if !f.wasDead { text.append("The old \(f.key.raw) still works.") }
            }
            return Words(.danger, replaced.isEmpty ? "The keys were not replaced" : "Some keys were not replaced", text.joined(separator: " "))
        }
    }

    /// One line about a sync of the key set to the relays, or nil when there were no relays.
    public static func syncSummary(failed: [String], total: Int) -> String? {
        guard total > 0 else { return nil }
        if failed.isEmpty { return total == 1 ? "The relay has the new keys." : "All \(total) relays have the new keys." }
        return "Not sent to \(failed.sorted().joined(separator: ", ")). The app tries again on the next refresh."
    }
}

/// How the keychain guards one key.
public struct KeyProtection: Equatable, Sendable {
    public enum Needs: Sendable { case faceNow, anyFace, nothing }

    public var inEnclave: Bool
    public var canBeCopied: Bool
    /// It can go to iCloud or into a backup.
    public var canSync: Bool
    /// What each use asks for. Nil: the keychain did not say.
    public var needs: Needs?
    public var made: Date?

    public init(inEnclave: Bool = true, canBeCopied: Bool = false, canSync: Bool = false, needs: Needs? = .faceNow, made: Date? = nil) {
        self.inEnclave = inEnclave
        self.canBeCopied = canBeCopied
        self.canSync = canSync
        self.needs = needs
        self.made = made
    }

    public var leaves: Bool { !inEnclave || canBeCopied || canSync }
}

/// The keys of this iPhone, as the keychain has them now.
public struct PhoneKeys: Equatable, Sendable {
    public struct Entry: Equatable, Identifiable, Sendable {
        public enum State: Equatable, Sendable { case works, dead, unsafe, missing }

        public var key: PhoneKey
        /// Nil: the keychain has no such key.
        public var protection: KeyProtection?
        /// Face ID was set up again after the key was made.
        public var isDead: Bool
        public var id: String { key.raw }

        public init(key: PhoneKey, protection: KeyProtection? = KeyProtection(), isDead: Bool = false) {
            self.key = key
            self.protection = protection
            self.isDead = isDead
        }

        public var state: State {
            guard let protection else { return .missing }
            // The connection key asks for nothing: the notification service uses it on a locked iPhone.
            if protection.leaves || (key != .transport && protection.needs == .nothing) { return .unsafe }
            return isDead ? .dead : .works
        }
    }

    /// The keys that exist, the default keys first.
    public var signing: [Entry]
    public var transport: Entry?

    public init(signing: [Entry] = [], transport: Entry? = nil) {
        self.signing = signing
        self.transport = transport
    }

    public var isReady: Bool { transport != nil && !signing.isEmpty }
    /// The rows of the list. With no signing key at all, the first ones are missing. A key that the
    /// owner deleted is not.
    public var rows: [Entry] { signing.isEmpty ? PhoneKey.defaults.map { Entry(key: $0, protection: nil) } : signing }
}
