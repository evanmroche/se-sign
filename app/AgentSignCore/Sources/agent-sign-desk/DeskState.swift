#if os(macOS)
import CryptoKit
import Foundation
import LocalAuthentication
import AgentSignCore
import AgentSignDeskUI

/// Fills the snapshot that the menu and the main window show: the paired relays, the keys, the
/// YubiKey, and the history. The poll loop sends its results here. It also changes the keys.
/// Use it on the main thread only.
@MainActor
final class DeskState {
    /// For a time inside a text.
    nonisolated static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    let model = DeskModel()
    private let store: DeskStore
    private let keyManager: DeskKeyManager
    private let agentSocket: String
    private var reachable: [String: Bool] = [:]
    private var agentReading: Task<Void, Never>?
    private var diskReading = false
    private var historyStamp: Date?
    /// The number of YubiKeys at the last read of the serial. nil: read it at the next chance.
    private var serialFor: Int?
    private var serialReading = false
    /// For tests: replaces ykman. Off the main thread.
    var readSerial: @Sendable () -> String? = { try? YubiKeyManager.serial() }
    /// For tests: which slots hold something. Off the main thread.
    var readSlots: @Sendable (_ serial: String) -> Set<String>? = { YubiKeyManager.usedSlots(serial: $0) }
    /// For tests: why this Mac cannot make a key with Touch ID.
    var macKeyTrouble: () -> DeskSnapshot.MacKeyTrouble? = {
        guard SecureEnclave.isAvailable else { return .noEnclave }
        var why: NSError?
        if LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &why) { return nil }
        return .touchID(DeskKeyRules.touchIDProblem(why?.code))
    }
    /// For tests: makes the key file.
    var makeEnclaveKey: (_ name: String, _ allowPassword: Bool) throws -> DeskStore.DeskKey

    init(store: DeskStore, agentSocket: String = "") {
        self.store = store
        self.agentSocket = agentSocket
        makeEnclaveKey = { try store.makeEnclaveKey($0, allowPassword: $1) }
        self.keyManager = DeskKeyManager(store: store, agentSocket: agentSocket, transport: { try store.transport() })
        model.set(\.version, ReleaseVersion.app.text)
        model.actions.refresh = { [unowned self] in refresh() }
        model.actions.addFromYubiKey = { [unowned self] in await addFromYubiKey($0) }
        model.actions.prepareDeleteFromYubiKey = { [unowned self] in await prepareDeleteFromYubiKey($0) }
        model.actions.perform = { [unowned self] in await perform($0, typed: $1, pin: $2) }
        model.actions.createMacKey = { [unowned self] in await createMacKey(kind: $0, label: $1, allowPassword: $2) }
        model.actions.makeMacKeys = { [unowned self] in await makeMacKeys(allowPassword: $0) }
        model.actions.pair = { [unowned self] in await pair($0, device: $1) }
        model.actions.removeRelay = { [unowned self] in await removeRelay($0) }
        model.actions.sendKeys = { [unowned self] in await sendKeys($0) }
        model.actions.setDeviceName = { [unowned self] name in edit { try store.setDevice(name) } }
        model.actions.trustHost = { [unowned self] fp, name, relay in edit { try store.trust(fp, as: name, relay: relay) } }
        model.actions.renameHost = { [unowned self] fps, name in edit { try store.renameHost(fps, to: name) } }
        model.actions.removeHost = { [unowned self] fps in edit { try store.removeHosts(fps) } }
        model.actions.exportHistory = { CardText.export(store.history.entries(), withKey: true) }
        model.actions.readYubiKey = { [unowned self] in readYubiKeyAgain() }
        refresh()
    }

    /// Reads the history, when it changed, and asks for the state of the keys, off the main thread.
    private func refreshFromDisk() {
        guard !diskReading else { return }
        diskReading = true
        let store = store, last = historyStamp
        Task.detached { () async -> Void in
            let stamp = store.history.stamp, dead = store.deadKeys()
            let entries = stamp != last ? store.history.entries() : nil
            await MainActor.run {
                self.diskReading = false
                self.historyStamp = stamp
                self.dead = dead
                if let entries { self.model.set(\.history, entries) }
                self.showKeys()
            }
        }
    }

    private var dead: Set<String> = []

    private func showKeys() {
        model.set(\.keys, store.keys.map {
            .init(name: $0.name, fingerprint: (try? SSHPublicKey(line: $0.line))?.fingerprint ?? "?", publicKey: $0.line,
                  isEnclave: $0.isEnclave, protection: $0.protectionText, dead: dead.contains($0.name))
        })
    }

    /// Reads the serial and the slots once after a YubiKey came or went, or after a change. Not while the desk works on a request:
    /// ykman and the ssh-agent cannot use the YubiKey at the same time.
    private func refreshSerial(_ count: Int) {
        guard serialFor != count, !serialReading else { return }
        guard count == 1 else {
            serialFor = count
            model.set(\.yubiKey.serial, nil)
            model.set(\.yubiKey.used, nil)
            return
        }
        guard PollGate.shared.isIdle, YubiKeyManager.ykman != nil else { return }
        serialReading = true
        serialFor = count
        let read = readSerial, readSlots = readSlots
        Task.detached { () async -> Void in
            let serial = read(), used = serial.flatMap(readSlots)
            await MainActor.run {
                self.serialReading = false
                // Another YubiKey can be there since then.
                guard self.serialFor == 1 else { return }
                self.model.set(\.yubiKey.serial, serial)
                self.model.set(\.yubiKey.used, used)
            }
        }
    }

    /// Reads the agent's keys off the main thread: the agent can wait for a YubiKey touch.
    private func refreshAgent() {
        guard agentReading == nil, !agentSocket.isEmpty else { return }
        let m = keyManager
        agentReading = Task.detached { () async -> Void in
            let names = Set(m.agentYubiKeys().keys)
            await MainActor.run {
                self.agentReading = nil
                self.model.set(\.yubiKey.loaded, names)
            }
        }
    }

    // MARK: Key changes

    /// Runs `work` off the main thread, keeps how it ended for the page, and reads the keys again. Only
    /// one change runs at a time: a second click while one runs changes nothing (keyWork is set on the
    /// main actor before the first await, so two clicks cannot both pass). `fact`: what a failure is.
    private func change(_ what: DeskSnapshot.KeyWork, _ fact: String, _ work: @escaping @Sendable () async throws -> DeskKeyManager.Outcome) async -> KeyEnd {
        let end: KeyEnd
        switch await alone(what, work) {
        case .success(let o): end = o.end
        case .failure(let e):
            end = KeyEnd(fact, failed: e)
            if (e as? DeskKeyRules.Refusal).map(Self.notNow.contains) == true { return end }
        }
        model.set(\.keyMessage, end.words)
        return end
    }

    /// Nothing was started.
    private static let notNow = [CardText.Keys.anotherChange, CardText.Keys.updateRuns].map { DeskKeyRules.Refusal($0.oneText, $0) }

    /// Runs `work` off the main thread, with no other change of the keys or the relays, and reads
    /// everything again.
    private func alone<T: Sendable>(_ what: DeskSnapshot.KeyWork, _ work: @escaping @Sendable () async throws -> T) async -> Result<T, Error> {
        guard !model.snapshot.keyBusy else { return .failure(Self.notNow[0]) }
        // An update must not replace the app in the middle of a key change.
        guard PollGate.shared.enterKeyChange() else {
            return .failure(Self.notNow[1])
        }
        defer { PollGate.shared.leaveKeyChange() }
        model.set(\.keyWork, what)
        let r = await Task.detached { () async -> Result<T, Error> in
            do { return .success(try await work()) } catch { return .failure(error) }
        }.value
        // The sheet shows its end when this returns, and the page behind it must show the new state.
        await agentReading?.value
        refresh()
        await agentReading?.value
        model.set(\.keyWork, nil)
        return r
    }

    // MARK: Relays and hosts

    private func pair(_ link: PairingLink, device: String) async -> Result<DeskKeyManager.Paired, PairError> {
        let m = keyManager
        let r = await alone(.pairing) { () async throws -> DeskKeyManager.Paired in
            // The window makes and adds keys only where the owner asks for it, so not here.
            let p = try await m.pair(link, device: device, enclave: false, yubikey: false)
            _ = await m.syncAfter(p)
            return p
        }
        return r.mapError { $0 as? PairError ?? PairError(.other("\($0)"), "\($0)") }
    }

    private func removeRelay(_ rk: String) async -> Result<DeskKeyManager.Removal, DeskKeyRules.Refusal> {
        let m = keyManager, store = store
        let r = await alone(.removingRelay) { try await m.remove(DeskKeyRules.relay(rk, in: store.relaysForWrite())) }
        return r.mapError { $0 as? DeskKeyRules.Refusal ?? DeskKeyRules.Refusal("\($0)") }
    }

    private func sendKeys(_ rk: String) async -> String? {
        let m = keyManager
        switch await alone(.sending, { await m.sync(rk: rk) }) {
        case .success(let r): return r.failed.keys.first.flatMap(r.problem) ?? (r.synced.isEmpty ? "This Mac is not paired with that relay." : nil)
        case .failure(let e): return "\(e)"
        }
    }

    /// A short change of a file. Returns why it did not work, or nil.
    private func edit(_ work: () throws -> Void) -> String? {
        defer { refresh() }
        do { try work() } catch { return "\(error)" }
        return nil
    }

    /// Runs a change that the owner confirmed in its sheet.
    func perform(_ a: KeyAction, typed: String, pin: String) async -> KeyEnd {
        let m = keyManager, fact = a.failed
        switch a {
        case .newMac: return await createMacKey(kind: .login, label: "", allowPassword: false)
        case .replaceMac(let n):
            if let e = touchIDTrouble(fact) { return KeyEnd(e.words, next: .tryAgain) }
            return await change(a.work, fact) { try await m.replaceMacKey(n) }
        case .deleteMac(let n):
            return await change(a.work, fact) { try await m.deleteMacKey(n, confirm: typed) }
        case .removeYubiKey(let n):
            return await change(a.work, fact) { try await m.removeYubiKeyKey(n, confirm: typed) }
        case .loadYubiKey:
            defer { readYubiKeyAgain() }
            return await change(a.work, fact) { try m.load(pin: pin) }
        case .createOnYubiKey(let n):
            let model = model
            // Another program can have filled the slot meanwhile.
            defer { readYubiKeyAgain() }
            return await change(a.work, fact) {
                try await m.createOnYubiKey(n, pin: pin) { Task { @MainActor in if model.snapshot.keyBusy { model.set(\.keyWork, .touch) } } }
            }
        case .deleteFromYubiKey(let n, let serial, _):
            defer { readYubiKeyAgain() }
            let had = store.keys.contains { $0.name == n }
            let allowed = UserDefaults.standard.bool(forKey: DeskSettings.allowYubiKeyDeleteKey)
            let end = await change(a.work, fact) { try await m.deleteFromYubiKey(n, confirm: typed, pin: pin, allowed: allowed, serial: serial) }
            // The setting allows one delete. A try that deleted nothing does not use it up.
            if had, !store.keys.contains(where: { $0.name == n }) { DeskSettings.turnOffYubiKeyDelete() }
            return end
        }
    }

    private func readYubiKeyAgain() {
        serialFor = nil
        refresh()
    }

    /// Before the question: finds the one YubiKey plugged in, and checks that its slot holds the key
    /// that Agent Sign holds for `name` (no PIN). nil, with the reason in keyMessage, when not.
    func prepareDeleteFromYubiKey(_ name: String) async -> KeyAction? {
        guard !model.snapshot.keyBusy else { return nil }
        let m = keyManager
        model.set(\.keyWork, .checking)
        let r = await Task.detached { () -> Result<YubiKeyManager.Target, Error> in
            Result { try m.yubiKeyDeleteTarget(name) }
        }.value
        model.set(\.keyWork, nil)
        switch r {
        case .success(let t):
            return .deleteFromYubiKey(name, serial: t.serial, fingerprint: t.fingerprint)
        case .failure(let e):
            model.set(\.keyMessage, KeyEnd("\(name) was not deleted", failed: e).words)
            return nil
        }
    }

    /// Why this Mac makes no key with Touch ID now. nil: it can.
    private func touchIDTrouble(_ fact: String) -> KeyEnd? {
        switch macKeyTrouble() {
        case nil: return nil
        case .noEnclave?: return KeyEnd(Words(.danger, fact, "This Mac has no Secure Enclave. A YubiKey works."))
        case .touchID(let why)?: return KeyEnd(Words(.danger, fact, why), next: .password)
        case .other(let why)?: return KeyEnd(Words(.danger, fact, why), next: .tryAgain)
        }
    }

    /// One more key of this Mac. A key that the login password can use is weaker for its whole life, so
    /// only the owner allows that.
    func createMacKey(kind: KeyKind, label: String, allowPassword: Bool) async -> KeyEnd {
        let fact = KeyAction.newMac.failed
        if let e = touchIDTrouble(fact), !(allowPassword && e.next == .password) { return e }
        let m = macKeyMaker(allowPassword: allowPassword)
        return await change(.making, fact) { try await m.createMacKey(kind: kind, label: label) }
    }

    private func macKeyMaker(allowPassword: Bool) -> DeskKeyManager {
        let m = DeskKeyManager(store: store, agentSocket: agentSocket, transport: { [store] in try store.transport() })
        let make = makeEnclaveKey
        m.makeEnclaveKey = { try make($0, allowPassword) }
        return m
    }

    /// No key, no relay, and no file that cannot be read: nobody set up this Mac yet.
    var isNew: Bool { model.snapshot.relays.isEmpty && model.snapshot.keys.isEmpty && model.snapshot.unreadableFile == nil }

    /// Makes mac-login and mac-git, if they are missing. The owner asked for it. A key that the login
    /// password can use is weaker for its whole life, so only the owner allows that.
    func makeMacKeys(allowPassword: Bool) async {
        let trouble = macKeyTrouble()
        switch trouble {
        case .touchID? where allowPassword: break
        case .some:
            model.set(\.macKeyTrouble, trouble)
            return
        case nil: break
        }
        let m = macKeyMaker(allowPassword: allowPassword), store = store
        let r = await alone(.making) { () async throws -> Void in
            for (kind, name) in [(KeyKind.login, "mac-login"), (.git, "mac-git")] where !(try store.keysForWrite().contains { $0.name == name }) {
                _ = try await m.createMacKey(kind: kind, label: "")
            }
        }
        if case .failure(let e) = r { model.set(\.macKeyTrouble, .other(KeyEnd("", failed: e).words.sentence ?? "")) } else { model.set(\.macKeyTrouble, nil) }
    }

    func addFromYubiKey(_ name: String) async {
        let m = keyManager
        _ = await change(.adding, "\(name) was not added") { try await m.addFromYubiKey(name) }
    }

    /// Reads the paired relays, the keys, and the YubiKey again.
    func refresh() {
        let data = store.data, hosts = store.hosts, now = Date()
        let lines = Dictionary(store.keys.map { ($0.name, $0.line) }, uniquingKeysWith: { $1 })
        model.set(\.device, store.device)
        model.set(\.relays, store.relays.map { r in
            let up = reachable[r.rk], record = data.relays[r.rk], fault = up == false ? record?.fault : nil
            return .init(name: r.name, url: r.url.absoluteString, rk: r.rk, reachable: up,
                         viaLocal: r.localURL != nil && RelayClient.lastRoute(r.rk) == .local, lastAnswer: up == true ? nil : record?.lastAnswer,
                         problem: fault?.text, trouble: fault?.trouble(relay: r.name), unpaired: fault?.trouble(relay: r.name) == .unpaired, keysStale: r.keysStale == true,
                         unsentKeys: record?.unsentKeys(lines), heldKey: record?.heldKey, device: r.device, paired: r.paired)
        })
        showKeys()
        let info = hosts.info
        model.set(\.hosts, hosts.names.map { .init(fingerprint: $0.key, name: $0.value, trusted: info[$0.key]?.trusted, relay: info[$0.key]?.relay) }
            .sorted { ($0.name, $0.fingerprint) < ($1.name, $1.fingerprint) })
        model.set(\.access, OpenAccess.open(data.access, now: now).map { .init(id: $0.id, relay: $0.relay, until: $0.until) })
        model.set(\.unreadableFile, store.unreadableFile)
        // The setup offers only what works on this Mac. An error of a try stays until the next one.
        if isNew {
            if case .other? = model.snapshot.macKeyTrouble {} else { model.set(\.macKeyTrouble, macKeyTrouble()) }
        }
        let count = YubiKeyLoader.pluggedInCount()
        model.set(\.yubiKey.count, count)
        model.set(\.yubiKey.hasYkman, YubiKeyManager.ykman != nil)
        refreshSerial(count)
        refreshFromDisk()
        refreshAgent()
    }

    /// Takes the requests that wait for an answer, the open one first.
    func waiting(_ list: [DeskWaiting]) {
        model.set(\.waiting, list.map {
            .init(id: $0.id, relay: $0.relay, act: $0.act, expires: $0.expires, kind: $0.kind, level: $0.level, note: $0.note)
        })
    }

    /// Takes which relays answered. What the desk did is in the history.
    func record(reachable: [String: Bool]) {
        self.reachable = reachable
        model.set(\.polled, true)
        refresh()
    }
}
#endif
