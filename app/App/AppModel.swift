import SESignCore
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
    @Published var keysReady = PhoneKey.allCases.allSatisfy { Keys.exists($0) }
    @Published var someKeys = PhoneKey.allCases.contains { Keys.exists($0) }
    @Published var notificationsAllowed: Bool?
    @Published var pairing: PairingLink?
    @Published var opened: Opened?
    @Published var notice: String?
    @Published var hostPins: [String: String] = Store.hostPins
    @Published var history: [String] = Store.history

    // MARK: Keys

    /// Makes only the keys that are missing, so an update that adds a key keeps the others.
    func createMissingKeys() {
        do {
            let missing = PhoneKey.allCases.filter { !Keys.exists($0) }
            for k in missing { try Keys.create(k) }
            Store.log("Created keys: \(missing.map { $0.name ?? "transport" }.joined(separator: ", "))")
            notice = "Made the missing keys. Pair each relay again, so it learns them."
        } catch {
            notice = "Key creation failed: \(error.localizedDescription)"
        }
        keysReady = PhoneKey.allCases.allSatisfy { Keys.exists($0) }
        someKeys = PhoneKey.allCases.contains { Keys.exists($0) }
        reload()
    }

    func createKeys() {
        do {
            for k in PhoneKey.allCases { try Keys.create(k) }
            Store.log("Created new keys")
            notice = "New keys made. Install the new public keys on each host, and pair each relay again."
        } catch {
            notice = "Key creation failed: \(error.localizedDescription)"
        }
        keysReady = PhoneKey.allCases.allSatisfy { Keys.exists($0) }
        someKeys = PhoneKey.allCases.contains { Keys.exists($0) }
        reload()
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

    /// Sends the push token to each relay that does not have the current one.
    func syncTokens() async {
        guard let token = Store.apnsToken else { return }
        for r in Store.relays where Store.tokenSent[r.rk] != token {
            do {
                try await RelayClient(relay: r).sendToken(token, env: Store.apnsEnv)
                var sent = Store.tokenSent
                sent[r.rk] = token
                Store.tokenSent = sent
            } catch {
                relayErrors[r.rk] = "Push token not sent: \(error)"
            }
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
        if !keysReady { createMissingKeys() }
        var keys: [String: String] = [:]
        for k in PhoneKey.signing { if let n = k.name, let line = Keys.sshLine(k) { keys[n] = line } }
        guard keys.count == PhoneKey.signing.count, let transport = Keys.publicPoint(.transport) else {
            return "The keys are missing. Create them first."
        }
        let relay = link.relay
        // Two relays with one name would get the same certificate principal (security review M3).
        if let other = Store.relays.first(where: { $0.name == relay.name && $0.rk != relay.rk }) {
            return "A different relay named \(other.name) (rk \(other.rk)) is already paired. Forget it first if it was replaced."
        }
        do {
            let res = try await RelayClient(relay: relay).pair(code: link.code, device: UIDevice.current.name,
                                                               apnsToken: Store.apnsToken ?? "", apnsEnv: Store.apnsEnv,
                                                               keys: keys, transportKey: transport)
            // The relay must say the same rk that the link's key gives.
            guard res.rk == relay.rk else { return "The relay answered with another identity (\(res.rk))." }
            Store.save(relay)
            if let t = Store.apnsToken {
                var sent = Store.tokenSent
                sent[relay.rk] = t
                Store.tokenSent = sent
            }
            Store.log("Paired \(relay.name)")
            reload()
            await refresh()
            return nil
        } catch {
            return "\(error)"
        }
    }

    func forget(_ r: Relay) {
        Store.forget(r)
        Store.log("Forgot \(r.name)")
        reload()
    }

    // MARK: Requests

    func refresh() async {
        var all: [Pending] = []
        for r in Store.relays {
            do {
                for req in try await RelayClient(relay: r).pending() {
                    all.append(Pending(relay: r, request: req, review: Checks.review(req, relay: r, context: Store.checkContext())))
                }
                relayErrors[r.rk] = nil
            } catch {
                relayErrors[r.rk] = "\(error)"
            }
        }
        pending = all.sorted { $0.request.created < $1.request.created }
        history = Store.history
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
        var p = Store.hostPins
        p[fp] = nil
        Store.hostPins = p
        reload()
    }

    func reload() {
        relays = Store.relays
        hostPins = Store.hostPins
        history = Store.history
    }
}
