import Foundation

/// What a signing key does. The kind comes from the key's name, so a device can hold more than
/// one key of a kind ("login", "login-work") and every key still gets the full check for its kind
/// (design: "Adding and deleting keys").
public enum KeyKind: String, CaseIterable, Codable {
    case login
    case git
    case sshCA = "ssh-ca"

    public var label: String {
        switch self {
        case .login: return "SSH login"
        case .git: return "Git signing"
        case .sshCA: return "SSH access (certificates)"
        }
    }
}

/// The rules for key names. Pure Foundation, so the rules are the same on every platform.
///
/// A name is `<device prefix><kind>` or `<device prefix><kind>-<label>`:
/// - the phone: prefix "", for example "login", "git-work", "ssh-ca-lab"
/// - the desk's Mac Secure Enclave keys: prefix "mac-", for example "mac-login", "mac-git-oss"
/// - the desk's YubiKey keys have fixed names, one for each PIV slot: "yk-login" (9a),
///   "yk-git" (9c), "yk-ca" (9d). They are not made with `make`.
///
/// Every name also matches the relay's rule: `^[a-z0-9-]{1,32}$`.
public enum KeyNames {
    /// The relay's limit for a key name (relay: keyNameRE).
    public static let maxLength = 32
    /// The phone's transport key. It is never a signing key, and the owner cannot delete it.
    public static let reserved: Set<String> = ["transport"]

    public static let phonePrefix = ""
    public static let macPrefix = "mac-"

    /// True when `name` passes the relay's rule. It looks at bytes: as a Character, "1" with a
    /// combining mark or a keycap also sorts between "0" and "9".
    public static func isValidRelayName(_ name: String) -> Bool {
        (1...maxLength).contains(name.utf8.count) && name.unicodeScalars.allSatisfy { isLetterOrDigit($0) || $0 == "-" }
    }

    private static func isLetterOrDigit(_ u: Unicode.Scalar) -> Bool { ("a"..."z").contains(u) || ("0"..."9").contains(u) }

    /// Makes a label safe for a name: lowercase, every run of other characters becomes one "-",
    /// no "-" at either end. "Work Laptop!" becomes "work-laptop". Empty when nothing is left.
    public static func slug(_ label: String) -> String {
        var out = ""
        var dash = false
        for u in label.lowercased().unicodeScalars {
            if isLetterOrDigit(u) {
                if dash && !out.isEmpty { out.append("-") }
                out.unicodeScalars.append(u)
                dash = false
            } else {
                dash = true
            }
        }
        return out
    }

    /// The name for a new key, or nil if the result breaks a rule (too long, reserved).
    /// An empty label gives the kind's plain name ("login", "mac-git").
    public static func make(kind: KeyKind, label: String, prefix: String) -> String? {
        let s = slug(label)
        let name = prefix + kind.rawValue + (s.isEmpty ? "" : "-\(s)")
        guard isValidRelayName(name), !reserved.contains(name), self.kind(of: name, prefix: prefix) == kind else { return nil }
        return name
    }

    /// The kind of a key name with the given device prefix, or nil if the name is not one.
    /// "ssh-ca-x" is ssh-ca, never login or git; "login-x" is login.
    public static func kind(of name: String, prefix: String) -> KeyKind? {
        guard isValidRelayName(name), name.hasPrefix(prefix) else { return nil }
        let rest = String(name.dropFirst(prefix.count))
        // Longest kind first, so "ssh-ca..." is never read as something shorter.
        for k in KeyKind.allCases.sorted(by: { $0.rawValue.count > $1.rawValue.count }) {
            if rest == k.rawValue { return k }
            if rest.hasPrefix(k.rawValue + "-") {
                let label = rest.dropFirst(k.rawValue.count + 1)
                // The label must be a slug: no empty parts, no "-" at either end.
                guard !label.isEmpty, slug(String(label)) == label else { return nil }
                return k
            }
        }
        return nil
    }

    /// The phone's kind for a name, or nil. The transport key has none.
    public static func phoneKind(_ name: String) -> KeyKind? {
        reserved.contains(name) ? nil : kind(of: name, prefix: phonePrefix)
    }

    /// The desk's Mac Secure Enclave kind for a name ("mac-login-x"), or nil.
    public static func macKind(_ name: String) -> KeyKind? { kind(of: name, prefix: macPrefix) }

    /// The desk's YubiKey keys: the fixed name, the PIV slot, and the kind of each.
    public struct YubiKeySlot: Equatable {
        public let name: String
        public let slot: String
        public let kind: KeyKind
        /// The words libykcs11 puts in the agent's comment for this slot.
        public let agentComment: String
    }

    public static let yubiKeySlots: [YubiKeySlot] = [
        YubiKeySlot(name: "yk-login", slot: "9a", kind: .login, agentComment: "PIV Authentication"),
        YubiKeySlot(name: "yk-git", slot: "9c", kind: .git, agentComment: "Digital Signature"),
        YubiKeySlot(name: "yk-ca", slot: "9d", kind: .sshCA, agentComment: "Key Management"),
    ]

    public static func yubiKeySlot(named name: String) -> YubiKeySlot? { yubiKeySlots.first { $0.name == name } }

    /// The typed check before a key is deleted: the owner must type the key's exact name.
    /// Only spaces and newlines at either end are ignored. Case matters.
    public static func confirmationMatches(typed: String, name: String) -> Bool {
        !name.isEmpty && typed.trimmingCharacters(in: .whitespacesAndNewlines) == name
    }
}
