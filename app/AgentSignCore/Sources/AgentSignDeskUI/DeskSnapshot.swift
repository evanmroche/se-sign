#if os(macOS)
import AgentSignCore
import Foundation

/// Everything that the window and the menu show, as a plain value: the desk fills it, a sample can
/// hold any state, and no view reads a file or asks a relay. The switches are in UserDefaults
/// (`DeskSettings`): a sample sets them with `defaultAppStorage`.
public struct DeskSnapshot: Equatable {
    /// The name of this Mac on the relays.
    public var device: String
    /// The version of this app.
    public var version: String
    public var relays: [RelayInfo]
    public var keys: [KeyInfo]
    public var yubiKey: YubiKeyInfo
    /// By name.
    public var hosts: [HostInfo]
    /// Requests that wait for an answer, the open one first.
    public var waiting: [Waiting]
    /// SSH access that this Mac approved and that still takes new logins.
    public var access: [Access]
    /// What this Mac did, newest first. It is on disk, so a restart keeps it.
    public var history: [HistoryEntry]
    /// True after the first poll.
    public var polled: Bool
    /// How the last change of the keys ended.
    public var keyMessage: Words?
    /// What changes the keys or the relays now. Only one change runs at a time.
    public var keyWork: KeyWork?
    public var keyBusy: Bool { keyWork != nil }
    /// Why this Mac has no keys of its own. nil: it has some, or nobody tried to make them yet.
    public var macKeyTrouble: MacKeyTrouble?
    /// The path of a file of the desk that cannot be read.
    public var unreadableFile: String?
    public var fleet: FleetSnapshot

    public init(device: String = "mac-desk", version: String = "", relays: [RelayInfo] = [], keys: [KeyInfo] = [],
                yubiKey: YubiKeyInfo = YubiKeyInfo(), hosts: [HostInfo] = [], waiting: [Waiting] = [], access: [Access] = [],
                history: [HistoryEntry] = [], polled: Bool = false, keyMessage: Words? = nil, keyWork: KeyWork? = nil, macKeyTrouble: MacKeyTrouble? = nil,
                unreadableFile: String? = nil, fleet: FleetSnapshot = FleetSnapshot()) {
        self.device = device
        self.version = version
        self.relays = relays
        self.keys = keys
        self.yubiKey = yubiKey
        self.hosts = hosts
        self.waiting = waiting
        self.access = access
        self.history = history
        self.polled = polled
        self.keyMessage = keyMessage
        self.keyWork = keyWork
        self.macKeyTrouble = macKeyTrouble
        self.unreadableFile = unreadableFile
        self.fleet = fleet
    }

    public enum KeyWork: Equatable {
        case making, replacing, adding, loading, removing, deleting
        /// The YubiKey blinks, or will soon.
        case touch
        /// Looks at the YubiKey, before the question.
        case checking
        case pairing, removingRelay, sending

        public var text: String {
            switch self {
            case .making: return "Making the key"
            case .replacing: return "Replacing the key"
            case .adding: return "Adding the key"
            case .loading: return "Loading the YubiKey"
            case .removing: return "Removing the key"
            case .deleting: return "Deleting the key"
            case .touch: return "Touch the YubiKey"
            case .checking: return "Checking the YubiKey"
            case .pairing: return "Pairing"
            case .removingRelay: return "Removing the relay"
            case .sending: return "Sending the keys"
            }
        }
    }

    public enum MacKeyTrouble: Equatable {
        case noEnclave
        /// Touch ID cannot be used now, and what to do.
        case touchID(String)
        case other(String)
    }

    public struct RelayInfo: Identifiable, Equatable {
        public var id: String { rk }
        public var name: String
        public var url: String
        public var rk: String
        /// nil: not polled yet.
        public var reachable: Bool?
        /// True when the last answer came through the relay's local URL (offline fallback).
        public var viaLocal: Bool
        /// When it answered last, for a relay that does not answer now.
        public var lastAnswer: Date?
        /// Why the last call failed, as it came.
        public var problem: String?
        /// The same, for our own words.
        public var trouble: RelayTrouble?
        /// The relay no longer knows this Mac.
        public var unpaired: Bool
        /// The relay does not have the newest key list yet.
        public var keysStale: Bool
        /// The names of the keys that it does not have as they are now. nil: not known.
        public var unsentKeys: [String]?
        /// The key that it does not take, because another device there has one with that name.
        public var heldKey: String?
        /// The name of this Mac there. nil: paired before the desk stored it.
        public var device: String?
        public var paired: Date?

        public init(name: String, url: String, rk: String, reachable: Bool? = nil, viaLocal: Bool = false, lastAnswer: Date? = nil,
                    problem: String? = nil, trouble: RelayTrouble? = nil, unpaired: Bool = false, keysStale: Bool = false,
                    unsentKeys: [String]? = nil, heldKey: String? = nil, device: String? = nil, paired: Date? = nil) {
            self.name = name
            self.url = url
            self.rk = rk
            self.reachable = reachable
            self.viaLocal = viaLocal
            self.lastAnswer = lastAnswer
            self.problem = problem
            self.trouble = trouble
            self.unpaired = unpaired
            self.keysStale = keysStale
            self.unsentKeys = unsentKeys
            self.heldKey = heldKey
            self.device = device
            self.paired = paired
        }
    }

    public struct KeyInfo: Identifiable, Equatable {
        public var id: String { name }
        public var name: String
        public var fingerprint: String
        /// The public key as one line for authorized_keys.
        public var publicKey: String
        public var isEnclave: Bool
        /// What guards a Mac key: "Touch ID" or "login password".
        public var protection: String
        /// The key no longer works, for example after Touch ID was set up again.
        public var dead: Bool

        public init(name: String, fingerprint: String, publicKey: String = "", isEnclave: Bool, protection: String = "Touch ID", dead: Bool = false) {
            self.name = name
            self.fingerprint = fingerprint
            self.publicKey = publicKey
            self.isEnclave = isEnclave
            self.protection = protection
            self.dead = dead
        }

        public var source: String { isEnclave ? protection : "YubiKey" }
        /// The PIV slot of a YubiKey key, nil for a Mac key.
        public var slot: String? { isEnclave ? nil : KeyNames.yubiKeySlot(named: name)?.slot }
    }

    public struct YubiKeyInfo: Equatable {
        /// How many YubiKeys are plugged in.
        public var count: Int
        /// The YubiKey slot names the ssh-agent shows a key for.
        public var loaded: Set<String>
        public var serial: String?
        /// nil: nobody looked for ykman yet.
        public var hasYkman: Bool?
        /// The slot names that hold a key or a certificate, also one that the ssh-agent does not show.
        /// nil: not known, for example without ykman.
        public var used: Set<String>?

        public init(count: Int = 0, loaded: Set<String> = [], serial: String? = nil, hasYkman: Bool? = nil, used: Set<String>? = nil) {
            self.count = count
            self.loaded = loaded
            self.serial = serial
            self.hasYkman = hasYkman
            self.used = used
        }

        /// No key is on it. Agent Sign cannot make the first one.
        public var isEmpty: Bool { count == 1 && loaded.isEmpty && used == [] }

        public var plugged: Bool { count > 0 }
    }

    /// A YubiKey slot that Agent Sign does not hold a key for.
    public struct SlotInfo: Identifiable, Equatable {
        public var id: String { name }
        public var name: String
        public var slot: String
        public var kindLabel: String
        /// The ssh-agent shows a key for the slot.
        public var inAgent: Bool
    }

    /// A host key that the owner named.
    public struct HostInfo: Identifiable, Equatable {
        public var id: String { fingerprint }
        public var fingerprint: String
        public var name: String
        /// nil: trusted before this version.
        public var trusted: Date?
        /// The relay whose request it was trusted on, if any.
        public var relay: String?

        public init(fingerprint: String, name: String, trusted: Date? = nil, relay: String? = nil) {
            self.fingerprint = fingerprint
            self.name = name
            self.trusted = trusted
            self.relay = relay
        }
    }

    public struct Waiting: Identifiable, Equatable {
        public var id: String
        public var relay: String
        /// What the request does, in one line.
        public var act: String
        public var expires: Date
        /// These two give the row its symbol.
        public var kind: RequestKind
        public var level: RiskLevel
        /// What is unusual, in our own words, for example "unknown host key".
        public var note: String?

        public init(id: String, relay: String, act: String, expires: Date, kind: RequestKind = .unknown, level: RiskLevel = .routine, note: String? = nil) {
            self.id = id
            self.relay = relay
            self.act = act
            self.expires = expires
            self.kind = kind
            self.level = level
            self.note = note
        }
    }

    public struct Access: Identifiable, Equatable {
        /// The ID of the request.
        public var id: String
        public var relay: String
        /// The end of new logins. An open login can last longer.
        public var until: Date

        public init(id: String, relay: String, until: Date) {
            self.id = id
            self.relay = relay
            self.until = until
        }
    }

    /// The YubiKey slots that Agent Sign holds no key for: add the agent's key, or make one.
    public var freeSlots: [SlotInfo] {
        KeyNames.yubiKeySlots.filter { s in !keys.contains { $0.name == s.name } }.map {
            SlotInfo(name: $0.name, slot: $0.slot, kindLabel: $0.kind.label, inAgent: yubiKey.loaded.contains($0.name))
        }
    }
}
#endif
