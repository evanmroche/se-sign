import AgentSignCore

/// A change of the keys that has a sheet. A new Mac key has a form of its own.
public enum KeyAction: Identifiable, Equatable {
    case newMac
    /// A new key in the place of one that stopped working.
    case replaceMac(String)
    case deleteMac(String)
    case removeYubiKey(String)
    /// The key name, and the YubiKey and key that the desk checked: the sheet shows them, and the
    /// delete refuses another YubiKey.
    case deleteFromYubiKey(String, serial: String, fingerprint: String)
    case createOnYubiKey(String)
    case loadYubiKey

    public var id: String { "\(self)" }

    public var keyName: String {
        switch self {
        case .replaceMac(let n), .deleteMac(let n), .removeYubiKey(let n), .deleteFromYubiKey(let n, _, _), .createOnYubiKey(let n): return n
        case .newMac, .loadYubiKey: return ""
        }
    }

    private var slot: KeyNames.YubiKeySlot? { KeyNames.yubiKeySlot(named: keyName) }

    public var needsPIN: Bool {
        switch self {
        case .deleteFromYubiKey, .createOnYubiKey, .loadYubiKey: return true
        case .newMac, .replaceMac, .deleteMac, .removeYubiKey: return false
        }
    }

    /// Takes a key out of Agent Sign. The owner types its name first.
    public var isDestructive: Bool {
        switch self {
        case .deleteMac, .removeYubiKey, .deleteFromYubiKey: return true
        case .newMac, .replaceMac, .createOnYubiKey, .loadYubiKey: return false
        }
    }

    /// The question and what the change does. `relays`: the names of the paired ones.
    public func question(relays: [String]) -> Words {
        let slot = slot?.slot ?? "?"
        switch self {
        case .newMac: return Words(.plain, "New Mac key")
        case .replaceMac(let n):
            return Words(.plain, "Replace \(n)?", "Agent Sign makes a new key with the same name. Then install its public key where you used the old one.")
        case .deleteMac(let n): return Words(.plain, "Delete \(n)?", KeyRules.deleteText(relays: relays))
        case .removeYubiKey(let n): return Words(.plain, "Remove \(n) from Agent Sign?", "The key stays on the YubiKey in slot \(slot). You can add it again.")
        case .deleteFromYubiKey(let n, _, _): return Words(.plain, "Delete \(n) from the YubiKey?", KeyRules.deleteText(relays: []))
        case .createOnYubiKey:
            return Words(.plain, "Make the \(self.slot?.kind.shortLabel ?? "") key on the YubiKey", "Slot \(slot) is empty. Each use needs a touch.")
        case .loadYubiKey: return Words(.plain, "Load the YubiKey", "Enter the PIN. \(Self.oneTry)")
        }
    }

    /// The title once the question is answered.
    public var title: String {
        let q = question(relays: []).fact
        return q.hasSuffix("?") ? String(q.dropLast()) : q
    }

    private static let oneTry = "Agent Sign uses it for one try."

    /// Over the field for the PIN.
    public var pinText: String {
        switch self {
        case .deleteFromYubiKey: return "Enter the PIN. \(Self.oneTry) The YubiKey locks after 3 wrong PINs."
        default: return question(relays: []).sentence ?? ""
        }
    }

    public var button: String {
        switch self {
        case .newMac, .createOnYubiKey: return "Make key"
        case .replaceMac: return "Replace"
        case .deleteMac(let n), .deleteFromYubiKey(let n, _, _): return "Delete \(n)"
        case .removeYubiKey(let n): return "Remove \(n)"
        case .loadYubiKey: return "Load"
        }
    }

    /// What the owner types the name for.
    public var typeLabel: String {
        switch self {
        case .deleteFromYubiKey: return "Type \(keyName) to go on"
        case .removeYubiKey: return "Type \(keyName) to remove it"
        default: return "Type \(keyName) to delete it"
        }
    }

    /// The title of a bad end.
    public var failed: String {
        switch self {
        case .newMac, .createOnYubiKey: return "The key was not made"
        case .replaceMac(let n): return "\(n) was not replaced"
        case .deleteMac(let n), .deleteFromYubiKey(let n, _, _): return "\(n) was not deleted"
        case .removeYubiKey(let n): return "\(n) was not removed"
        case .loadYubiKey: return "The YubiKey was not loaded"
        }
    }

    #if os(macOS)
    public var work: DeskSnapshot.KeyWork {
        switch self {
        case .newMac, .createOnYubiKey: return .making
        case .replaceMac: return .replacing
        case .deleteMac, .deleteFromYubiKey: return .deleting
        case .removeYubiKey: return .removing
        case .loadYubiKey: return .loading
        }
    }
    #endif
}
