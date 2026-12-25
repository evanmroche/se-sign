import AgentSignCore
import LocalAuthentication

extension AppModel {
    /// Reads the keys again. A keychain that cannot be read now changes nothing on the screen.
    func reloadKeys() {
        guard let now = try? Keys.health() else { return }
        if now != keys { keys = now }
        Store.startKeyStates(now.signing.map(\.key.raw))
    }

    /// Why this iPhone cannot make keys now, with `Open Settings` as the next step. Nil: it can.
    func keyObstacle() -> Words? {
        var e: NSError?
        guard !LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &e), let e else { return nil }
        return Biometry.obstacle(LAError.Code(rawValue: e.code))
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

    /// `only`: the keys that failed the last time. The result shows after the sheet.
    func replaceKeys(only: [PhoneKey]? = nil, typed: String) async -> KeyChanger.Outcome {
        let out = await finish(await keyChanger.replaceAll(only: only, typed: typed))
        if case .replaced(let r) = out {
            say(r.words, r.failed.isEmpty ? nil : .init(title: "Try again", action: .replaceAgain(r.failed.map(\.key))))
        }
        return out
    }

    /// After a change, the relays get the new list. The owner does not wait for them.
    private func finish(_ out: KeyChanger.Outcome) async -> KeyChanger.Outcome {
        reloadKeys()
        if out.changedKeys { Task { await engine.sendKeys() } }
        return out
    }

    func deleteRefusal(_ k: PhoneKey) -> String? {
        KeyRules.deleteRefusal(k, signing: keys.signing.map(\.key.raw), relays: engine.relays.map(\.name))
    }

    func keyPage(_ name: String, isNew: Bool = false) -> KeyPageModel? {
        guard let e = keys.rows.first(where: { $0.key.raw == name }) else { return nil }
        return KeyPageModel(e, publicKey: Keys.sshLine(e.key), fingerprint: Keys.fingerprint(e.key), home: home(), isNew: isNew)
    }
}
