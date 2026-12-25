import AgentSignCore
import SwiftUI
import UIKit
import UserNotifications

/// The app's state: paired relays, waiting requests, keys, and notification permission.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    struct Pending: Identifiable {
        var relay: Relay
        var request: SignRequest
        var review: Review
        var id: String { relay.rk + request.id }
    }

    /// A request opened in a sheet.
    struct Opened: Identifiable {
        var controller: ApprovalController
        var id: String
    }

    @Published var relays: [Relay] = Store.relays
    @Published var pending: [Pending] = []
    @Published var relayErrors: [String: String] = [:]
    /// The signing keys that exist now, the default keys first.
    @Published var keys: [PhoneKey] = PhoneKey.signing
    /// A result from a key sheet. It shows after the sheet closes (`showPendingNotice`), because
    /// iOS drops an alert that opens while a sheet is still on screen.
    var pendingNotice: String?
    /// When stale relays were last sent the key set from `refresh`, so a relay that is down is
    /// tried once a minute, not on every refresh.
    private var lastStaleSync = Date.distantPast
    private var lastTokenSync = Date.distantPast
    private var tokenSyncRuns = false
    /// Something changed while `syncTokens` ran.
    private var tokenSyncAgain = false
    private var asksChannel = false
    @Published var transportReady = Keys.exists(.transport)
    /// True when the transport key and at least one signing key exist, so the phone can pair.
    var keysReady: Bool { transportReady && !keys.isEmpty }
    var someKeys: Bool { transportReady || !keys.isEmpty }
    @Published var notificationsAllowed: Bool?
    @Published var pairing: PairingLink?
    @Published var opened: Opened?
    @Published var notice: String?
    @Published var hostPins: [String: String] = Store.hostPins
    @Published var history: [String] = Store.history

    // MARK: Keys

    func reloadKeys() {
        let now = PhoneKey.signing
        if now != keys { keys = now }
        let t = Keys.exists(.transport)
        if t != transportReady { transportReady = t }
    }

    /// True when the app should offer to make the first keys. A key the owner deleted on purpose
    /// is not offered again.
    var needsFirstKeys: Bool { KeyRules.needsFirstKeys(transportExists: transportReady, signingCount: keys.count) }

    /// Makes the transport key if it is missing, and the default signing keys if there is no
    /// signing key at all (the first start).
    func createMissingKeys() async {
        var made: [String] = []
        do {
            if !Keys.exists(.transport) {
                try Keys.create(.transport)
                made.append("transport")
            }
            if PhoneKey.signing.isEmpty {
                for k in PhoneKey.defaults {
                    try Keys.create(k)
                    made.append(k.raw)
                }
            }
            if !made.isEmpty {
                for name in made { Store.log(.madeKey, name) }
                notice = "Made the keys: \(made.joined(separator: ", "))."
                // A new transport key is a new identity: the relays only know the old one.
                if made.contains("transport") && !Store.relays.isEmpty { notice! += " Pair each relay again." }
            }
        } catch {
            notice = "Key creation failed: \(error)"
        }
        reloadKeys()
        reload()
        if made.contains(where: { $0 != "transport" }), let s = await syncKeys() { notice = (notice ?? "") + " " + s }
    }

    /// Replaces every signing key with a new key of the same name. The transport key stays, so
    /// the relays still know this phone and get the new public keys at once.
    func createKeys() async {
        do {
            if !Keys.exists(.transport) { try Keys.create(.transport) }
            let current = PhoneKey.signing
            for k in current.isEmpty ? PhoneKey.defaults : current { try Keys.create(k) }
            Store.log(.replacedKeys)
            notice = "New keys made. Install the new public keys on each host and on GitHub."
        } catch {
            notice = "Key creation failed: \(error)"
        }
        reloadKeys()
        reload()
        if let s = await syncKeys() { notice = (notice ?? "") + " " + s }
    }

    /// The name a new key of this kind and label gets, or why it cannot be made.
    func newKeyName(kind: KeyKind, label: String) -> KeyRules.NewName {
        KeyRules.newName(kind: kind, label: label, existing: keys.map(\.raw))
    }

    /// Makes one new signing key, then sends the new key set to every relay.
    /// Returns an error to show in the form, or nil.
    func createKey(kind: KeyKind, label: String) async -> String? {
        reloadKeys()
        let result = newKeyName(kind: kind, label: label)
        guard let name = result.name, let key = PhoneKey(name: name) else { return result.text }
        guard !Keys.exists(key) else { return "A key named \(name) already exists." }
        do {
            try Keys.create(key)
        } catch {
            return "Key creation failed: \(error)"
        }
        Store.log(.madeKey, name)
        reloadKeys()
        reload()
        let synced = await syncKeys()
        pendingNotice = "Made the key \(name). Install its public key where you use it." + (synced.map { " " + $0 } ?? "")
        return nil
    }

    /// Why a key cannot be deleted now, or nil.
    func deleteRefusal(_ k: PhoneKey) -> String? {
        KeyRules.deleteRefusal(k, signing: keys.map(\.raw), pairedRelays: Store.relays.count)
    }

    /// Deletes one signing key after the owner's Face ID or passcode: takes it off the list,
    /// destroys it in the Secure Enclave, then sends the new key set to every relay.
    /// Returns an error to show, or nil.
    func deleteKey(_ k: PhoneKey) async -> String? {
        reloadKeys()
        if let why = deleteRefusal(k) { return why }
        do {
            try await Keys.confirmOwner(reason: "Delete key \(k.raw)")
        } catch {
            return "\(error)"
        }
        // Check again: the list may have changed while Face ID was showing.
        reloadKeys()
        if let why = deleteRefusal(k) { return why }
        keys.removeAll { $0 == k }
        guard Keys.delete(k), !Keys.exists(k) else {
            reloadKeys()
            return "The keychain did not delete \(k.raw)."
        }
        Store.log(.deletedKey, k.raw)
        reloadKeys()
        reload()
        let synced = await syncKeys()
        pendingNotice = "Deleted the key \(k.raw)." + (synced.map { " " + $0 } ?? "")
        return nil
    }

    /// Shows the result of a key sheet once the sheet has closed.
    func showPendingNotice() {
        guard let p = pendingNotice else { return }
        pendingNotice = nil
        notice = p
    }

    /// The authorized_keys line of every signing key, by name.
    func keyLines() -> [String: String] {
        var lines: [String: String] = [:]
        for k in PhoneKey.signing { if let n = k.name, let line = Keys.sshLine(k) { lines[n] = line } }
        return lines
    }

    /// Sends the whole key set to each paired relay (`POST /v1/keys`). A relay that fails is
    /// marked stale and tried again on the next refresh. Returns a line for the owner, or nil
    /// when there was no relay to send to.
    @discardableResult
    func syncKeys(onlyStale: Bool = false) async -> String? {
        let targets = Store.relays.filter { !onlyStale || $0.keysStale == true }
        guard !targets.isEmpty else { return nil }
        let lines = keyLines()
        var failed: [String] = []
        for r in targets {
            // The relay needs at least one key. Without one, keep the relay stale.
            guard !lines.isEmpty else {
                failed.append(r.name)
                Store.setKeysStale(true, rk: r.rk)
                relayErrors[r.rk] = "Keys not sent: this iPhone has no signing key."
                continue
            }
            do {
                try await RelayClient(relay: r).updateKeys(lines)
                Store.setKeysStale(false, rk: r.rk)
                Store.noteSentKeys(r.rk, lines)
            } catch {
                failed.append(r.name)
                Store.setKeysStale(true, rk: r.rk)
                relayErrors[r.rk] = "Keys not sent: \(error)"
            }
        }
        // Another change may have run while this one waited on the network. A relay could then
        // hold the older set, so mark every target stale: the next refresh sends the newest set.
        if keyLines() != lines {
            for r in targets { Store.setKeysStale(true, rk: r.rk) }
            lastStaleSync = .distantPast
        }
        reload()
        return KeyRules.syncSummary(failed: failed, total: targets.count)
    }

    // MARK: Notifications

    func checkNotifications() async {
        let s = await UNUserNotificationCenter.current().notificationSettings()
        notificationsAllowed = s.authorizationStatus == .authorized
        if notificationsAllowed == true { UIApplication.shared.registerForRemoteNotifications() }
    }

    func allowNotifications() async {
        let ok = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        notificationsAllowed = ok
        if ok { UIApplication.shared.registerForRemoteNotifications() }
    }

    private var bundleID: String { Bundle.main.bundleIdentifier ?? "" }

    /// Sends the push token, the notification key, and the build to each relay that does not have
    /// the current ones. One run at a time, so that a relay never keeps the older of two tokens.
    func syncTokens() async {
        guard !tokenSyncRuns else {
            tokenSyncAgain = true
            return
        }
        tokenSyncRuns = true
        defer { tokenSyncRuns = false }
        repeat {
            tokenSyncAgain = false
            lastTokenSync = Date()
            for r in Store.relays {
                do {
                    try await RelayClient(relay: r).syncPush(app: AppBuild.current, topic: bundleID)
                } catch {
                    relayErrors[r.rk] = "Push token not sent: \(error)"
                }
            }
        } while tokenSyncAgain
        askChannel()
    }

    /// Asks Apple for the channel of this build when it is not known. Nothing waits for this: the
    /// push token and the pairing must work without the answer.
    private func askChannel() {
        guard !asksChannel, !Store.relays.isEmpty, UIApplication.shared.applicationState == .active else { return }
        asksChannel = true
        Task {
            let new = await AppBuild.askChannel()
            asksChannel = false
            if new { await syncTokens() }
        }
    }

    // MARK: Pairing

    func openLink(_ url: URL) {
        do {
            pairing = try PairingLink(url.absoluteString)
        } catch {
            notice = "\(error)"
        }
    }

    func pair(_ link: PairingLink) async -> String? {
        reloadKeys()
        if needsFirstKeys { await createMissingKeys() }
        let keys = keyLines()
        guard !keys.isEmpty, let transport = Keys.publicPoint(.transport) else {
            return "The keys are missing. Create them first."
        }
        var relay = link.relay
        let device = Store.deviceName ?? UIDevice.current.name
        relay.device = device
        // Two relays with one name would get the same certificate principal (security review M3).
        if let other = Store.relays.first(where: { $0.name == relay.name && $0.rk != relay.rk }) {
            return "A different relay named \(other.name) (rk \(other.rk)) is already paired. Forget it first if it was replaced."
        }
        do {
            let res = try await RelayClient(relay: relay).pair(code: link.code, device: device,
                                                               apnsToken: "", apnsEnv: Store.apnsEnv,
                                                               keys: keys, transportKey: transport)
            // The relay must say the same rk that the link's key gives.
            guard res.rk == relay.rk else { return "The relay answered with another identity (\(res.rk))." }
            Store.save(relay)
            Store.noteSentKeys(relay.rk, keys)
            // A key change while the pairing waited went to the other relays only. Send this
            // relay the newest set on the next refresh.
            if keyLines() != keys { Store.setKeysStale(true, rk: relay.rk) }
            RelayClient.forgetPush(relay.rk)
            Store.log(.paired, relay.name)
            for notice in [res.updateNotice, RelayStatus.Push.notice(res.push, relay: relay.name, app: bundleID)] {
                if let notice { Store.log(notice) }
            }
            reload()
            await syncTokens()
            await refresh()
            return nil
        } catch {
            return "\(error)"
        }
    }

    func forget(_ r: Relay) {
        Store.forget(r)
        RelayClient.forgetPush(r.rk)
        Store.log(.removedRelay, r.name)
        dropForgotten()
        reload()
    }

    /// Removes the requests and the errors of relays that are no longer paired. A call that was
    /// under way can bring one back after the owner forgot the relay.
    private func dropForgotten() {
        let paired = Set(Store.relays.map(\.rk))
        pending.removeAll { !paired.contains($0.relay.rk) }
        for rk in relayErrors.keys where !paired.contains(rk) { relayErrors[rk] = nil }
    }

    // MARK: Requests

    func refresh() async {
        reloadKeys()
        // A relay that missed a key change gets the current key set again.
        if Store.relays.contains(where: { $0.keysStale == true }), Date().timeIntervalSince(lastStaleSync) >= 60 {
            lastStaleSync = Date()
            await syncKeys(onlyStale: true)
        }
        var all: [Pending] = []
        for r in Store.relays {
            do {
                for req in try await RelayClient(relay: r).pending() {
                    all.append(Pending(relay: r, request: req, review: Store.review(req, relay: r)))
                }
                relayErrors[r.rk] = nil
                Store.noteAnswer(r.rk)
            } catch {
                relayErrors[r.rk] = "\(error)"
                Store.noteFault(r.rk, error)
            }
        }
        pending = all.sorted { $0.request.created < $1.request.created }
        dropForgotten()
        history = Store.history
        // A relay can drop the token, or start to take a notification key, while the app is open.
        if Date().timeIntervalSince(lastTokenSync) >= 60 { await syncTokens() }
    }

    func open(_ p: Pending) {
        let c = ApprovalController(relay: p.relay, request: p.request)
        c.onFinished = { [weak self] in
            self?.opened = nil
            Task { await self?.refresh() }
        }
        opened = Opened(controller: c, id: p.relay.rk + p.request.id)
        Task { await c.refresh() }
    }

    func open(rid: String, rk: String) {
        guard let relay = Store.relay(rk: rk) else { return }
        let c = ApprovalController(relay: relay, requestID: rid)
        c.onFinished = { [weak self] in
            self?.opened = nil
            Task { await self?.refresh() }
        }
        opened = Opened(controller: c, id: rk + rid)
        Task { await c.refresh() }
    }

    func unpin(_ fp: String) {
        try? Store.removeHosts([fp])
        reload()
    }

    func reload() {
        relays = Store.relays
        hostPins = Store.hostPins
        history = Store.history
    }
}
