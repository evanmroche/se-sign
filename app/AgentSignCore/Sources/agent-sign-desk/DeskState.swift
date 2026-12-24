#if os(macOS)
import AppKit
import Foundation
import AgentSignCore
import SwiftUI

/// The desk's own settings keys (the shared ones are in Theme).
enum DeskSettings {
    /// "Allow deleting keys from the YubiKey". Off by default, off at each launch, off when the
    /// window closes, and off again after each delete.
    static let allowYubiKeyDeleteKey = "allowYubiKeyDelete"

    static func turnOffYubiKeyDelete() {
        UserDefaults.standard.set(false, forKey: allowYubiKeyDeleteKey)
    }
}

/// What the menu bar menu and the main window show: the paired relays, the keys, the YubiKey,
/// and the last requests. The poll loop sends its results here. Use it on the main thread only.
@MainActor
final class DeskState: ObservableObject {
    struct RelayInfo: Identifiable, Equatable {
        var id: String { rk }
        let name: String
        let url: String
        let rk: String
        /// nil: not polled yet.
        let reachable: Bool?
        /// True when the last answer came through the relay's local URL (offline fallback).
        var viaLocal = false
        var reachText: String { DeskState.reachText(reachable, viaLocal: viaLocal) }
    }

    struct KeyInfo: Identifiable, Equatable {
        var id: String { name }
        let name: String
        let fingerprint: String
        let isEnclave: Bool
        /// What guards a Mac key: "Touch ID" or "login password".
        var protection = "Touch ID"
        var source: String { isEnclave ? protection : "YubiKey" }
        /// The PIV slot of a YubiKey key, nil for a Mac key.
        var slot: String? { isEnclave ? nil : KeyNames.yubiKeySlot(named: name)?.slot }
        var sourceLong: String { isEnclave ? "Mac Secure Enclave, \(protection)" : "YubiKey, through the ssh-agent" }
    }

    struct Recent: Identifiable, Equatable {
        let id = UUID()
        let time: Date
        /// The full log line, for example: build-vm git signature "Fix it": approved
        let line: String
        let outcome: DeskEvent.Outcome

        /// The title and the result, without the relay and the kind: "Fix it": approved
        var summary: String {
            guard let q = line.firstIndex(of: "\"") else { return line }
            return String(line[q...])
        }

        var color: Color {
            // Never from the text: it holds a title that the relay's machine chose.
            switch outcome {
            case .approved, .approvedElsewhere: return Theme.online
            case .refused, .failed: return Theme.danger
            case .keyMissing: return Theme.warning
            case .denied, .ended: return Theme.idle
            }
        }

        var timeText: String { Recent.timeFormat.string(from: time) }

        static let timeFormat: DateFormatter = {
            let f = DateFormatter()
            f.dateStyle = .none
            f.timeStyle = .short
            return f
        }()
    }

    /// A YubiKey slot that Agent Sign does not hold a key for.
    struct SlotInfo: Identifiable, Equatable {
        var id: String { name }
        let name: String
        let slot: String
        let kindLabel: String
        /// The ssh-agent shows a key for the slot.
        let inAgent: Bool
    }

    /// A key change that needs the owner's confirmation. Each one is a dialog that says what
    /// happens, then a sheet: the typed key name, the YubiKey PIN, or both.
    enum KeyAction: Identifiable, Equatable {
        case deleteMac(String)
        case removeYubiKey(String)
        /// The key name, and the YubiKey and key that the desk checked: the dialog shows them,
        /// and the delete refuses another YubiKey.
        case deleteFromYubiKey(String, serial: String, fingerprint: String)
        case createOnYubiKey(String)

        var id: String { "\(self)" }

        var keyName: String {
            switch self {
            case .deleteMac(let n), .removeYubiKey(let n), .deleteFromYubiKey(let n, _, _), .createOnYubiKey(let n): return n
            }
        }

        private var slot: String { KeyNames.yubiKeySlot(named: keyName)?.slot ?? "?" }

        var needsTypedName: Bool {
            if case .createOnYubiKey = self { return false }
            return true
        }

        var needsPIN: Bool {
            switch self {
            case .deleteFromYubiKey, .createOnYubiKey: return true
            case .deleteMac, .removeYubiKey: return false
            }
        }

        var isDestructive: Bool {
            if case .createOnYubiKey = self { return false }
            return true
        }

        var title: String {
            switch self {
            case .deleteMac(let n): return "Delete \(n)?"
            case .removeYubiKey(let n): return "Remove \(n) from Agent Sign?"
            case .deleteFromYubiKey(let n, _, _): return "Delete \(n) from the YubiKey?"
            case .createOnYubiKey(let n): return "Make \(n) on the YubiKey?"
            }
        }

        var explanation: String {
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

        var button: String {
            switch self {
            case .deleteMac, .deleteFromYubiKey: return "Delete"
            case .removeYubiKey: return "Remove"
            case .createOnYubiKey: return "Make key"
            }
        }

        var runningText: String {
            switch self {
            case .createOnYubiKey: return "Making the key. Touch the YubiKey when it blinks."
            case .deleteFromYubiKey: return "Deleting from the YubiKey."
            case .deleteMac, .removeYubiKey: return "Working."
            }
        }
    }

    let store: DeskStore
    let keyManager: DeskKeyManager
    private let agentSocket: String
    @Published private(set) var device = "mac-desk"
    @Published private(set) var relays: [RelayInfo] = []
    @Published private(set) var keys: [KeyInfo] = []
    @Published private(set) var yubiKeyPlugged = false
    /// Newest last. At most `maxRecent`.
    @Published private(set) var recent: [Recent] = []
    @Published private(set) var polled = false
    /// The YubiKey slot names the ssh-agent shows a key for.
    @Published private(set) var agentYubiKeyNames: Set<String> = []
    /// The result of the last key change.
    @Published private(set) var keyMessage: String?
    @Published private(set) var keyBusy = false
    private var reachable: [String: Bool] = [:]
    private var agentReading = false
    static let maxRecent = 50

    init(store: DeskStore, agentSocket: String = "") {
        self.store = store
        self.agentSocket = agentSocket
        self.keyManager = DeskKeyManager(store: store, agentSocket: agentSocket, transport: { try store.transport() })
        refresh()
    }

    /// The YubiKey slots that Agent Sign holds no key for: add the agent's key, or make one.
    var freeSlots: [SlotInfo] {
        KeyNames.yubiKeySlots.filter { s in !keys.contains { $0.name == s.name } }.map {
            SlotInfo(name: $0.name, slot: $0.slot, kindLabel: $0.kind.label, inAgent: agentYubiKeyNames.contains($0.name))
        }
    }

    /// Reads the agent's keys off the main thread: the agent can wait for a YubiKey touch.
    private func refreshAgent() {
        guard !agentReading, !agentSocket.isEmpty else { return }
        agentReading = true
        let m = keyManager
        Task.detached { () async -> Void in
            let names = Set(m.agentYubiKeys().keys)
            await MainActor.run {
                self.agentReading = false
                self.set(\.agentYubiKeyNames, names)
            }
        }
    }

    // MARK: Key changes

    static let busyText = "Another key change is running. Wait for it to end."

    /// Runs `work` off the main thread, shows its result, and reads the keys again. Only one
    /// key change runs at a time: a second click while one runs does nothing (keyBusy is set
    /// on the main actor before the first await, so two clicks cannot both pass).
    private func change(_ work: @escaping @Sendable () async throws -> DeskKeyManager.Outcome) async -> String {
        guard !keyBusy else { return Self.busyText }
        // An update must not replace the app in the middle of a key change.
        guard PollGate.shared.enterKeyChange() else { return "An update is replacing the app. Try again after the restart." }
        defer { PollGate.shared.leaveKeyChange() }
        keyBusy = true
        let text = await Task.detached { () async -> String in
            do { return try await work().text } catch { return "\(error)" }
        }.value
        keyMessage = text
        keyBusy = false
        refresh()
        return text
    }

    /// Runs a confirmed action. Returns the text for the owner.
    func perform(_ a: KeyAction, typed: String, pin: String) async -> String {
        let m = keyManager
        switch a {
        case .deleteMac(let n):
            return await change { try await m.deleteMacKey(n, confirm: typed) }
        case .removeYubiKey(let n):
            return await change { try await m.removeYubiKeyKey(n, confirm: typed) }
        case .createOnYubiKey(let n):
            return await change { try await m.createOnYubiKey(n, pin: pin) }
        case .deleteFromYubiKey(let n, let serial, _):
            // Busy: change() would refuse. Keep the setting for the try the owner meant.
            guard !keyBusy else { return Self.busyText }
            // Read the setting, then turn it off: it allows one try, success or failure.
            let allowed = UserDefaults.standard.bool(forKey: DeskSettings.allowYubiKeyDeleteKey)
            DeskSettings.turnOffYubiKeyDelete()
            return await change { try await m.deleteFromYubiKey(n, confirm: typed, pin: pin, allowed: allowed, serial: serial) }
        }
    }

    /// Before the delete dialog: finds the one YubiKey plugged in, and checks that its slot holds
    /// the key Agent Sign holds for `name` (no PIN). nil, with the reason in keyMessage, when not.
    func prepareDeleteFromYubiKey(_ name: String) async -> KeyAction? {
        guard !keyBusy else { return nil }
        let m = keyManager
        keyBusy = true
        let r = await Task.detached { () -> Result<YubiKeyManager.Target, Error> in
            Result { try m.yubiKeyDeleteTarget(name) }
        }.value
        keyBusy = false
        switch r {
        case .success(let t):
            return .deleteFromYubiKey(name, serial: t.serial, fingerprint: t.fingerprint)
        case .failure(let e):
            keyMessage = "\(e)"
            DeskSettings.turnOffYubiKeyDelete()
            return nil
        }
    }

    func createMacKey(kind: KeyKind, label: String) async -> String {
        let m = keyManager
        return await change { try await m.createMacKey(kind: kind, label: label) }
    }

    func addFromYubiKey(_ name: String) async {
        let m = keyManager
        _ = await change { try await m.addFromYubiKey(name) }
    }

    /// Reads the paired relays, the keys, and the YubiKey again.
    func refresh() {
        set(\.device, store.device)
        set(\.relays, store.relays.map {
            RelayInfo(name: $0.name, url: $0.url.absoluteString, rk: $0.rk, reachable: reachable[$0.rk],
                      viaLocal: $0.localURL != nil && RelayClient.lastRoute($0.rk) == .local)
        })
        set(\.keys, store.keys.map {
            KeyInfo(name: $0.name, fingerprint: (try? SSHPublicKey(line: $0.line))?.fingerprint ?? "?", isEnclave: $0.isEnclave,
                    protection: $0.protectionText)
        })
        set(\.yubiKeyPlugged, YubiKeyLoader.isPluggedIn())
        refreshAgent()
    }

    /// Takes what the desk did since the last call, and which relays answered.
    func record(_ events: [DeskEvent], reachable: [String: Bool]) {
        self.reachable = reachable
        if !polled { polled = true }
        let now = Date()
        let requests = events.compactMap { e in e.outcome.map { Recent(time: now, line: e.line, outcome: $0) } }
        if !requests.isEmpty { recent = Array((recent + requests).suffix(Self.maxRecent)) }
        refresh()
    }

    /// Publishes only a changed value, so the window does not redraw every poll.
    private func set<T: Equatable>(_ path: ReferenceWritableKeyPath<DeskState, T>, _ value: T) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    enum Level { case online, idle, warning }

    /// The one-line status for the menu header and the window header.
    var status: (text: String, level: Level) {
        if relays.isEmpty { return ("No relays paired", .idle) }
        if !polled { return ("Starting", .idle) }
        let up = relays.filter { $0.reachable == true }.count
        let n = relays.count
        if up == n { return ("Watching \(n) \(n == 1 ? "relay" : "relays")", .online) }
        if up == 0 { return ("Cannot reach \(n == 1 ? "the relay" : "the relays")", .warning) }
        return ("Watching \(up) of \(n) relays", .warning)
    }

    static func color(_ l: Level) -> Color {
        switch l {
        case .online: return Theme.online
        case .idle: return Theme.idle
        case .warning: return Theme.warning
        }
    }

    static func color(reachable: Bool?) -> Color {
        switch reachable {
        case true?: return Theme.online
        case false?: return Theme.warning
        case nil: return Theme.idle
        }
    }

    nonisolated static func reachText(_ reachable: Bool?, viaLocal: Bool = false) -> String {
        switch reachable {
        case true?: return viaLocal ? "Connected (local)" : "Connected"
        case false?: return "Cannot reach"
        case nil: return "Waiting"
        }
    }

    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}
#endif
