#if os(macOS)
import Foundation
import AgentSignCore
import AgentSignDeskUI

/// Fills the snapshot that the menu and the main window show: the paired relays, the keys, the
/// YubiKey, and the last requests. The poll loop sends its results here. It also changes the keys.
/// Use it on the main thread only.
@MainActor
final class DeskState {
    typealias Recent = DeskSnapshot.Recent

    let model = DeskModel()
    private let store: DeskStore
    private let keyManager: DeskKeyManager
    private let agentSocket: String
    private var reachable: [String: Bool] = [:]
    private var agentReading = false

    init(store: DeskStore, agentSocket: String = "") {
        self.store = store
        self.agentSocket = agentSocket
        self.keyManager = DeskKeyManager(store: store, agentSocket: agentSocket, transport: { try store.transport() })
        model.set(\.version, ReleaseVersion.app.text)
        model.actions.refresh = { [unowned self] in refresh() }
        model.actions.addFromYubiKey = { [unowned self] in await addFromYubiKey($0) }
        model.actions.prepareDeleteFromYubiKey = { [unowned self] in await prepareDeleteFromYubiKey($0) }
        model.actions.perform = { [unowned self] in await perform($0, typed: $1, pin: $2) }
        model.actions.createMacKey = { [unowned self] in await createMacKey(kind: $0, label: $1) }
        refresh()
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
                self.model.set(\.yubiKey.loaded, names)
            }
        }
    }

    // MARK: Key changes

    static let busyText = "Another key change is running. Wait for it to end."

    /// Runs `work` off the main thread, shows its result, and reads the keys again. Only one
    /// key change runs at a time: a second click while one runs does nothing (keyBusy is set
    /// on the main actor before the first await, so two clicks cannot both pass).
    private func change(_ work: @escaping @Sendable () async throws -> DeskKeyManager.Outcome) async -> String {
        guard !model.snapshot.keyBusy else { return Self.busyText }
        // An update must not replace the app in the middle of a key change.
        guard PollGate.shared.enterKeyChange() else { return "An update is replacing the app. Try again after the restart." }
        defer { PollGate.shared.leaveKeyChange() }
        model.set(\.keyBusy, true)
        let text = await Task.detached { () async -> String in
            do { return try await work().text } catch { return "\(error)" }
        }.value
        model.set(\.keyMessage, text)
        model.set(\.keyBusy, false)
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
            guard !model.snapshot.keyBusy else { return Self.busyText }
            // Read the setting, then turn it off: it allows one try, success or failure.
            let allowed = UserDefaults.standard.bool(forKey: DeskSettings.allowYubiKeyDeleteKey)
            DeskSettings.turnOffYubiKeyDelete()
            return await change { try await m.deleteFromYubiKey(n, confirm: typed, pin: pin, allowed: allowed, serial: serial) }
        }
    }

    /// Before the delete dialog: finds the one YubiKey plugged in, and checks that its slot holds
    /// the key Agent Sign holds for `name` (no PIN). nil, with the reason in keyMessage, when not.
    func prepareDeleteFromYubiKey(_ name: String) async -> KeyAction? {
        guard !model.snapshot.keyBusy else { return nil }
        let m = keyManager
        model.set(\.keyBusy, true)
        let r = await Task.detached { () -> Result<YubiKeyManager.Target, Error> in
            Result { try m.yubiKeyDeleteTarget(name) }
        }.value
        model.set(\.keyBusy, false)
        switch r {
        case .success(let t):
            return .deleteFromYubiKey(name, serial: t.serial, fingerprint: t.fingerprint)
        case .failure(let e):
            model.set(\.keyMessage, "\(e)")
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
        model.set(\.device, store.device)
        model.set(\.relays, store.relays.map {
            .init(name: $0.name, url: $0.url.absoluteString, rk: $0.rk, reachable: reachable[$0.rk],
                  viaLocal: $0.localURL != nil && RelayClient.lastRoute($0.rk) == .local, keysStale: $0.keysStale == true)
        })
        model.set(\.keys, store.keys.map {
            .init(name: $0.name, fingerprint: (try? SSHPublicKey(line: $0.line))?.fingerprint ?? "?", publicKey: $0.line,
                  isEnclave: $0.isEnclave, protection: $0.protectionText)
        })
        model.set(\.hosts, store.pins.map { .init(fingerprint: $0.key, name: $0.value) }
            .sorted { ($0.name, $0.fingerprint) < ($1.name, $1.fingerprint) })
        model.set(\.yubiKey.count, YubiKeyLoader.pluggedInCount())
        refreshAgent()
    }

    /// Takes what the desk did since the last call, and which relays answered.
    func record(_ events: [DeskEvent], reachable: [String: Bool]) {
        self.reachable = reachable
        model.set(\.polled, true)
        let now = Date()
        let requests = events.compactMap { e in e.outcome.map { Recent(time: now, line: e.line, outcome: $0) } }
        if !requests.isEmpty { model.set(\.recent, Array((model.snapshot.recent + requests).suffix(DeskSnapshot.maxRecent))) }
        refresh()
    }
}
#endif
