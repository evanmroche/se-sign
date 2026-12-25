import AgentSignCore

/// A key change that needs the owner's confirmation. Each one is a dialog that says what
/// happens, then a sheet: the typed key name, the YubiKey PIN, or both.
public enum KeyAction: Identifiable, Equatable {
    case deleteMac(String)
    case removeYubiKey(String)
    /// The key name, and the YubiKey and key that the desk checked: the dialog shows them,
    /// and the delete refuses another YubiKey.
    case deleteFromYubiKey(String, serial: String, fingerprint: String)
    case createOnYubiKey(String)

    public var id: String { "\(self)" }

    public var keyName: String {
        switch self {
        case .deleteMac(let n), .removeYubiKey(let n), .deleteFromYubiKey(let n, _, _), .createOnYubiKey(let n): return n
        }
    }

    private var slot: String { KeyNames.yubiKeySlot(named: keyName)?.slot ?? "?" }

    public var needsTypedName: Bool {
        if case .createOnYubiKey = self { return false }
        return true
    }

    public var needsPIN: Bool {
        switch self {
        case .deleteFromYubiKey, .createOnYubiKey: return true
        case .deleteMac, .removeYubiKey: return false
        }
    }

    public var isDestructive: Bool {
        if case .createOnYubiKey = self { return false }
        return true
    }

    public var title: String {
        switch self {
        case .deleteMac(let n): return "Delete \(n)?"
        case .removeYubiKey(let n): return "Remove \(n) from Agent Sign?"
        case .deleteFromYubiKey(let n, _, _): return "Delete \(n) from the YubiKey?"
        case .createOnYubiKey(let n): return "Make \(n) on the YubiKey?"
        }
    }

    public var explanation: String {
        switch self {
        case .deleteMac:
            return "The key is destroyed in this Mac's Secure Enclave. This cannot be undone. Servers and git hosts that trust this key stop accepting it. Agent Sign sends the change to every paired relay."
        case .removeYubiKey:
            return "Agent Sign stops using the key, and the relays stop sending requests for it. The key stays on the YubiKey in slot \(slot). You can add it again later."
        case .deleteFromYubiKey(_, let serial, let fingerprint):
            return "The key \(fingerprint) in slot \(slot) of the YubiKey with serial \(serial) is destroyed. Agent Sign checked that this is the key it holds, and deletes nothing on another YubiKey. This cannot be undone. Servers and git hosts that trust this key stop accepting it. Agent Sign removes it and sends the change to every paired relay. Next you type the key name, then the YubiKey PIN. After this, \"Allow deleting keys from the YubiKey\" turns off."
        case .createOnYubiKey:
            return "Agent Sign makes a P-256 key in YubiKey slot \(slot), only if the slot is empty. Every signature needs a touch. Next you enter the YubiKey PIN. Agent Sign checks it first: it loads the YubiKey into the ssh-agent, so a YubiKey with no keys yet needs its first key made with ykman (see the README). Then touch the YubiKey when it blinks. Agent Sign sends the new key to every paired relay."
        }
    }

    public var button: String {
        switch self {
        case .deleteMac, .deleteFromYubiKey: return "Delete"
        case .removeYubiKey: return "Remove"
        case .createOnYubiKey: return "Make key"
        }
    }

    public var runningText: String {
        switch self {
        case .createOnYubiKey: return "Making the key. Touch the YubiKey when it blinks."
        case .deleteFromYubiKey: return "Deleting from the YubiKey."
        case .deleteMac, .removeYubiKey: return "Working."
        }
    }
}
