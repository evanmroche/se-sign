import AgentSignCore
import LocalAuthentication

extension AppModel {
    /// Reads the keys again. A keychain that cannot be read now changes nothing on the screen.
    /// `inFront`: the iPhone is unlocked, so a keychain that does not answer is a fault.
    func reloadKeys(inFront: Bool = false) {
        guard let now = try? Keys.health() else {
            if inFront, keyReading == .notYet { keyReading = .failed }
            return
        }
        if keyReading != .done { keyReading = .done }
        if now != keys { keys = now }
        // Only after the first answer: a keychain that cannot be read is no reason to set up a used iPhone.
        Store.startSetup(hasKeys: now.transport != nil || !now.signing.isEmpty)
        Store.startKeyStates(now.signing.map(\.key.raw))
    }

    /// Why this iPhone cannot make keys now, with `Open Settings` as the next step. Nil: it can.
    func keyObstacle() -> Words? {
        var e: NSError?
        guard !LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &e), let e else { return nil }
        return Biometry.obstacle(LAError.Code(rawValue: e.code), words)
    }

    /// Returns why it did not work, or nil.
    @discardableResult
    func makeMissingKeys(quiet: Bool = false) async -> Words? {
        let out = await finish(await keyChanger.makeMissing())
        guard case .failed(let why) = out else {
            // A new connection key is a new identity: the relays know only the old one.
            if case .made(let keys) = out, keys.contains(.transport), !engine.relays.isEmpty {
                say(PhoneText.pairAgain, .init(title: "Pair a relay…", action: .pair))
            }
            if case .made(let keys) = out, !quiet, keys.contains(where: { $0 != .transport }) { say(PhoneText.newKeys, .init(title: "Show the keys", action: .installKeys)) }
            return nil
        }
        if !quiet { say(why) }
        return why
    }

    func newKeyName(kind: KeyKind, label: String) -> KeyRules.NewName {
        KeyRules.newName(kind: kind, label: label, existing: keys.signing.map(\.key.raw))
    }

    /// The sheet shows a refusal or a failure itself, and closes on the other outcomes.
    func makeKey(kind: KeyKind, label: String) async -> KeyChanger.Outcome {
        let out = await finish(await keyChanger.make(kind: kind, label: label))
        if case .made(let new) = out, let k = new.first { path = [.key(k.raw)] }
        return out
    }

    func deleteKey(_ k: PhoneKey, typed: String) async -> KeyChanger.Outcome { await finish(await keyChanger.delete(k, typed: typed)) }

    /// `only`: the keys that failed the last time. The sheet shows the result.
    func replaceKeys(only: [PhoneKey]? = nil, typed: String) async -> KeyChanger.Outcome {
        await finish(await keyChanger.replaceAll(only: only, typed: typed))
    }

    /// After a change, the relays get the new list. The owner does not wait for them.
    private func finish(_ out: KeyChanger.Outcome) async -> KeyChanger.Outcome {
        reloadKeys()
        switch out {
        case .made(let new): setInstalled(new.filter { $0 != .transport }.map(\.raw), false)
        case .replaced(let r): setInstalled(r.replaced, false)
        default: break
        }
        if out.changedKeys { Task { await engine.sendKeys() } }
        return out
    }

    /// The owner put these keys where they belong, or they are new and nobody knows them.
    func setInstalled(_ names: [String], _ done: Bool) {
        objectWillChange.send()
        let others = Store.keysToInstall.filter { !names.contains($0) }
        Store.keysToInstall = done ? others : others + names
    }

    /// The steps for each key that exists.
    var keyInstalls: [KeyInstall] {
        let open = Store.keysToInstall, relay = engine.relays.last?.name
        return keys.signing.compactMap { e in
            Keys.sshLine(e.key).map { KeyInstall(e.key, line: $0, relay: relay, isDone: !open.contains(e.key.raw)) }
        }
    }

    func deleteRefusal(_ k: PhoneKey) -> String? {
        KeyRules.deleteRefusal(k, signing: keys.signing.map(\.key.raw), relays: engine.relays.map(\.name))
    }

    func keyPage(_ name: String, isNew: Bool = false) -> KeyPageModel? {
        guard let e = keys.rows.first(where: { $0.key.raw == name }) else { return nil }
        return KeyPageModel(e, publicKey: Keys.sshLine(e.key), fingerprint: Keys.fingerprint(e.key), home: home(), isNew: isNew)
    }
}
