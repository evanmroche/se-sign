#if os(macOS) && DEBUG
import AgentSignCore
import SwiftUI

extension DeskSnapshot {
    /// Keys of each kind, two relays, and hosts with one and two keys.
    static var samplePages: DeskSnapshot {
        func fingerprint(_ i: Int) -> String { "SHA256:\(i)m3v8Kq1rT5yUeWx0aBcDfGhJkLmNpQsTuVwXyZ2469" }
        func key(_ name: String, _ i: Int, mac: Bool) -> KeyInfo {
            KeyInfo(name: name, fingerprint: fingerprint(i), publicKey: "ecdsa-sha2-nistp256 AAAAE2VjZHNh\(i) \(name)", isEnclave: mac)
        }
        var s = sampleReady
        s.relays[0].rk = "3fa9c1d07be24856"
        s.relays[1].rk = "b80e52a4917cd36f"
        s.relays[0].device = "mac-desk"
        s.fleet = .sample()
        for i in 0..<2 { (s.fleet.parts[i].id, s.fleet.parts[i].name, s.fleet.parts[i].kind) = (s.relays[i].rk, s.relays[i].name, .relay) }
        s.keys = [key("mac-git", 1, mac: true), key("mac-login", 2, mac: true), key("yk-login", 3, mac: false), key("yk-git", 4, mac: false)]
        s.yubiKey = YubiKeyInfo(count: 1, loaded: ["yk-login", "yk-git"], serial: "12345678", hasYkman: true)
        s.hosts = [
            HostInfo(fingerprint: fingerprint(5), name: "backup", trusted: Sample.now.addingTimeInterval(-12 * 86_400)),
            HostInfo(fingerprint: fingerprint(6), name: "db-02", trusted: Sample.now.addingTimeInterval(-3600), relay: "build-vm"),
            HostInfo(fingerprint: fingerprint(7), name: "web-01", trusted: Sample.now.addingTimeInterval(-40 * 86_400), relay: "lab-vm"),
            HostInfo(fingerprint: fingerprint(8), name: "web-01"),
        ]
        return s
    }
}

/// The page of a state, and a sheet over it.
@MainActor
private func page(_ id: String, _ tab: DeskTab, open: Set<String> = [], on: [String: Bool] = [:], ends: [String] = [],
                  _ change: (inout DeskSnapshot) -> Void = { _ in }) -> Sample {
    var s = DeskSnapshot.samplePages
    change(&s)
    var actions = DeskActions()
    actions.lastAnswer = { _ in Sample.now.addingTimeInterval(-2) }
    return Sample(id, .window(WindowSamples.size.width, WindowSamples.size.height), settings: on, ends: ends) {
        DeskWindowView(model: DeskModel(s, actions: actions), navigation: DeskNavigation(tab, open: open))
    }
}

@MainActor
private func sheet<V: View>(_ id: String, _ tab: DeskTab, ends: [String] = [], desk change: (inout DeskSnapshot) -> Void = { _ in },
                            behind: (inout DeskSnapshot) -> Void = { _ in }, @ViewBuilder _ content: @escaping (DeskSnapshot) -> V) -> Sample {
    var s = DeskSnapshot.samplePages
    change(&s)
    // The page under the sheet, when the work changed it.
    var page = s
    page.keyWork = nil
    behind(&page)
    return Sample(id, .window(WindowSamples.size.width, WindowSamples.size.height), ends: ends) {
        let navigation = DeskNavigation(tab)
        DeskWindowView(model: DeskModel(page), navigation: navigation).sheet(isPresented: .constant(true)) { content(s).environmentObject(navigation) }
    }
}

/// The page of the relays, and its sheets.
final class RelaySamples: SampleSet {
    private static let link = "agentsign://pair?v=1&name=build-vm&url=https://signer.example.com&key=\(Data(repeating: 7, count: 32).base64URL)&code=\(Data(repeating: 9, count: 16).base64URL)"

    override var samples: [Sample] {
        let first = DeskNavigation.relayRow("3fa9c1d07be24856"), second = DeskNavigation.relayRow("b80e52a4917cd36f")
        return [
            page("desk.relays.empty", .relays, ends: ["Pair a relay..."]) { $0.relays = [] },
            page("desk.relay.open", .relays, open: [first], ends: ["Up to date"]) { $0.relays[1].viaLocal = false },
            page("desk.relay.behind", .relays, open: [first], ends: ["is behind.", "release is 1.4.0."]) { s in
                s.relays[1].viaLocal = false
                s.fleet = .sample(behind: true, automatic: false)
                for i in 0..<2 { (s.fleet.parts[i].id, s.fleet.parts[i].kind) = (s.relays[i].rk, .relay) }
                s.fleet.parts[1].version = "1.4.0+\(FleetSnapshot.sampleCommit)"
                (s.fleet.parts[1].state, s.fleet.parts[1].phase) = (.current, .current)
            },
            page("desk.vialocal", .relays, open: [second], ends: ["without the internet"]),
            page("desk.relay.trouble", .relays, open: [first], ends: ["every 30 seconds.", "Pair it again."]) { s in
                s.relays[0].reachable = false
                s.relays[0].lastAnswer = Sample.now.addingTimeInterval(-29 * 60)
                s.relays[0].trouble = .behindProxy
                s.relays[0].problem = "build-vm answered without a valid relay signature (HTTP 502)"
                s.relays[0].keysStale = true
                s.relays[1].reachable = false
                s.relays[1].unpaired = true
                s.relays[1].trouble = .unpaired
                s.relays[1].problem = "unauthorized"
            },
            sheet("desk.relay.remove", .relays, ends: ["again on the server."]) { s in
                RemoveRelaySheet(relay: s.relays[0], actions: DeskActions(), close: {})
            },
            sheet("desk.relay.finish", .relays, ends: ["Run this on build-vm:"], behind: { $0.relays.removeFirst() }) { s in
                RemoveRelaySheet(relay: s.relays[0], actions: DeskActions(),
                                 rest: Words(.notice, "Finish on the server", "build-vm did not answer, so it still has this Mac on its list. Run this on build-vm:",
                                             command: "sudo agent-sign unpair 'mac-desk'"), close: {})
            },
            pairing("desk.sheet.pair", ends: ["Name for relays", "Pair"]) { PairSheet(desk: $0, actions: DeskActions(), text: Self.link, close: {}) },
            pairing("desk.sheet.pair.install", ends: ["Install the relay", "relay/deploy/build.sh"]) { _ in ServerHelpSheet(topic: .relay, button: "Back", close: {}) },
            pairing("desk.sheet.agent", ends: ["Connect your agent", "sudo -iu agent"]) { _ in ServerHelpSheet(topic: .agent, close: {}) },
            pairing("desk.sheet.pair.empty", ends: ["Pairing link"]) { PairSheet(desk: $0, actions: DeskActions(), close: {}) },
            pairing("desk.sheet.pair.badlink", ends: ["agentsign://pair."]) { PairSheet(desk: $0, actions: DeskActions(), text: "https://signer.example.com", close: {}) },
            pairing("desk.sheet.pair.nokeys", ends: ["one key first."], keys: false) { PairSheet(desk: $0, actions: DeskActions(), close: {}) },
            pairing("desk.sheet.pair.working", ends: ["Pairing"]) { PairSheet(desk: $0, actions: DeskActions(), text: Self.link, isPairing: true, close: {}) },
            pairing("desk.sheet.pair.error", ends: ["remove the old one on build-vm:"]) {
                PairSheet(desk: $0, actions: DeskActions(), text: Self.link, error: PairError(.deviceTaken, ""), close: {})
            },
            pairing("desk.sheet.pair.done", ends: ["as a signing key"], behind: { $0.relays = [DeskSnapshot.samplePages.relays[0]] }) { s in
                let paired = DeskKeyManager.Paired(relay: Relay(name: "build-vm", url: URL(string: "https://signer.example.com")!, key: ""),
                                                   keys: s.keys.map { .init(name: $0.name, line: $0.publicKey) })
                PairSheet(desk: s, actions: DeskActions(), paired: paired, close: {})
            },
        ]
    }

    /// The first pairing, so no relay is there.
    private func pairing<V: View>(_ id: String, ends: [String], keys: Bool = true, behind: (inout DeskSnapshot) -> Void = { _ in }, @ViewBuilder _ content: @escaping (DeskSnapshot) -> V) -> Sample {
        sheet(id, .relays, ends: ends, desk: { s in
            s.relays = []
            if keys { s.keys.removeLast(2) } else { s.keys = [] }
        }, behind: behind, content)
    }
}

final class HostSamples: SampleSet {
    override var samples: [Sample] {
        [
            page("desk.hosts", .hosts, ends: ["2 keys"]),
            page("desk.hosts.open", .hosts, open: ["host.web-01"], ends: ["Trusted before this version"]) { s in
                var e = HistoryEntry.sampleUnknownHost
                if case .request(var r) = e.content {
                    r.unknownHostKey = "SHA256:9m3v8Kq1rT5yUeWx0aBcDfGhJkLmNpQsTuVwXyZ2469"
                    r.claims = [ClaimRow("Host", Claim("web-01")!)]
                    e.content = .request(r)
                }
                s.history = [e]
            },
            page("desk.hosts.empty", .hosts, ends: ["from the request."]) { $0.hosts = [] },
            sheet("desk.hosts.rename", .hosts, ends: ["Check each letter."]) { s in
                RenameHostSheet(host: DeskHost.all(s)[1], desk: s, typed: "web-0l", rename: { _, _ in nil }, close: {})
            },
            sheet("desk.hosts.remove", .hosts, ends: ["an unknown host."]) { s in
                RemoveHostSheet(host: DeskHost.all(s)[1], remove: { _ in nil }, close: {})
            },
            sheet("desk.hosts.remove.two", .hosts, ends: ["an unknown host."]) { s in
                RemoveHostSheet(host: DeskHost.all(s)[2], remove: { _ in nil }, close: {})
            },
        ]
    }
}

/// The page of the keys, and the sheets of a key change.
final class KeySamples: SampleSet {
    override var samples: [Sample] { pages + mac + yubiKey }

    private var pages: [Sample] {
        func out(_ s: inout DeskSnapshot) { s.yubiKey = .init(hasYkman: true) }
        return [
            page("desk.keys", .keys, open: [KeyList.row("mac-git")], ends: ["Not on this YubiKey yet"]),
            page("desk.yubikey.out", .keys, ends: ["not plugged in"], out),
            page("desk.yubikey.unloaded", .keys, ends: ["not loaded"]) { $0.yubiKey.loaded = [] },
            page("desk.slots.free", .keys, ends: ["Not on this YubiKey yet"]) { $0.keys.removeFirst(2) },
            page("desk.slots.inagent", .keys, ends: ["does not use it."]) { $0.yubiKey.loaded.insert("yk-ca") },
            page("desk.slots.unknown", .keys, ends: ["to see its keys"]) { s in
                s.keys.removeLast(2)
                s.yubiKey.loaded = []
            },
            page("desk.ykman", .keys, ends: ["Making keys needs ykman"]) { $0.yubiKey.hasYkman = false },
            page("desk.yubikey.two", .keys, ends: ["make or delete keys."]) { $0.yubiKey.count = 2 },
            page("desk.keybusy", .keys, ends: ["Making the key"]) { $0.keyWork = .making },
            page("desk.keymessage", .keys, ends: ["Made mac-git"]) { s in
                s.keys.removeLast(2)
                s.yubiKey = .init(hasYkman: true)
                s.keyMessage = Words(.ok, "Made mac-git")
            },
            page("desk.keymessage.failed", .keys, ends: ["then try again."]) { s in
                s.keys[0].dead = true
                s.yubiKey.loaded = []
                s.keyMessage = Words(.danger, "yk-git was not deleted", CardText.Keys.twoYubiKeys)
            },
            page("desk.deleteallowed", .keys, open: [KeyList.row("yk-git")], on: [DeskSettings.allowYubiKeyDeleteKey: true], ends: ["Delete from"]) { $0.keys.removeFirst(2) },
            page("desk.keys.password", .keys, ends: ["login password"]) { s in
                s.keys[1].protection = MacKeyProtection.password.text
                out(&s)
            },
            page("desk.keys.empty", .keys, ends: ["Make a Mac key"]) { s in
                s.keys = []
                s.yubiKey = .init()
            },
        ]
    }

    private func change(_ id: String, _ action: KeyAction, _ stage: KeySheet.Stage = .question, typed: String = "", ends: [String],
                        behind: (inout DeskSnapshot) -> Void = { _ in }, desk: (inout DeskSnapshot) -> Void = { _ in }) -> Sample {
        sheet(id, .keys, ends: ends, desk: desk, behind: behind) { KeySheet(action: action, desk: $0, actions: DeskActions(), stage: stage, typed: typed, close: {}) }
    }

    private func end(_ tone: Tone, _ fact: String, _ sentence: String? = nil, command: String? = nil, key: String? = nil, next: KeyEnd.Next = .nothing) -> KeySheet.Stage {
        .end(KeyEnd(Words(tone, fact, sentence, command: command), publicKey: key, next: next))
    }

    private func form(_ id: String, kind: KeyKind = .login, label: String = "", noTouchID: String? = nil, ends: [String], login: Bool = true) -> Sample {
        sheet(id, .keys, ends: ends, desk: { if !login { $0.keys.remove(at: 1) } }) {
            NewMacKeyForm(existing: $0.keys.map(\.name), make: { _, _, _ in KeyEnd(Words(.ok, "")) }, done: { _ in }, cancel: {}, kind: kind, label: label, noTouchID: noTouchID)
        }
    }

    private var mac: [Sample] {
        return [
            form("desk.sheet.newmackey", label: "work", ends: ["mac-login-work"]),
            form("desk.sheet.newmackey.exists", ends: ["needs a label."]),
            form("desk.sheet.newmackey.password", kind: .git, label: "work", noTouchID: DeskKeyRules.touchIDProblem(-7), ends: ["life of the key."]),
            change("desk.sheet.newmackey.done", .newMac, end(.ok, "Made mac-git-work", key: "ecdsa"), ends: ["public key"], behind: { s in
                s.keys.insert(.init(name: "mac-git-work", fingerprint: s.keys[0].fingerprint, isEnclave: true), at: 1)
            }),
            change("desk.sheet.replace", .replaceMac("mac-git"), ends: ["used the old one."]) { $0.keys[0].dead = true },
            change("desk.sheet.delete", .deleteMac("mac-login"), ends: ["same key again."]),
            change("desk.sheet.delete.last", .deleteMac("mac-git"), ends: ["make another key."]) { $0.keys.removeLast(3) },
            change("desk.sheet.delete.done", .deleteMac("mac-login"), end(.ok, "Deleted mac-login"), ends: ["Deleted mac-login"], behind: { $0.keys.remove(at: 1) }),
            change("desk.sheet.delete.failed", .deleteMac("mac-login"), end(.danger, "mac-login was not deleted", CardText.Keys.cannotReadFiles("/Users/ada/.config/agent-sign/desk/keys.json").oneText, next: .tryAgain),
                   ends: ["Nothing was changed.", "Show in Finder"]) { $0.unreadableFile = "/Users/ada/.config/agent-sign/desk/keys.json" },
        ]
    }

    private var yubiKey: [Sample] {
        let delete = KeyAction.deleteFromYubiKey("yk-git", serial: "12345678", fingerprint: "SHA256:4m3v8Kq1rT5yUeWx0aBcDfGhJkLmNpQsTuVwXyZ2469")
        let make = KeyAction.createOnYubiKey("yk-ca")
        return [
            change("desk.sheet.ykremove", .removeYubiKey("yk-git"), ends: ["add it again."]),
            change("desk.sheet.ykremove.done", .removeYubiKey("yk-git"), end(.ok, "Removed yk-git"), ends: ["Removed yk-git"], behind: { $0.keys.removeLast() }),
            change("desk.sheet.ykdelete", delete, typed: "yk-git", ends: ["same key again."]),
            change("desk.sheet.ykdelete.pin", delete, .pin, ends: ["3 wrong PINs."]),
            change("desk.sheet.ykdelete.running", delete, .running, ends: ["Deleting the key"]) { $0.keyWork = .deleting },
            change("desk.sheet.ykdelete.done", delete, end(.ok, "Deleted yk-git"), ends: ["Deleted yk-git"], behind: { $0.keys.removeLast(); $0.yubiKey.loaded = ["yk-login"] }),
            change("desk.sheet.ykdelete.failed", delete, end(.danger, "yk-git was not deleted", CardText.pin(.wrong).oneText, next: .tryAgain), ends: ["3 wrong PINs."]),
            change("desk.sheet.ykmake", make, ends: ["3 wrong PINs."]),
            change("desk.sheet.ykmake.running", make, .running, ends: ["Touch the YubiKey"]) { $0.keyWork = .touch },
            change("desk.sheet.ykmake.done", make, end(.ok, "Made yk-ca", key: "ecdsa"), ends: ["public key"], behind: { s in
                s.keys.append(.init(name: "yk-ca", fingerprint: s.keys[0].fingerprint, isEnclave: false))
                s.yubiKey.loaded.insert("yk-ca")
            }),
            change("desk.sheet.ykmake.empty", .createOnYubiKey("yk-login"), ends: ["come back here:"]) { s in
                s.keys.removeLast(2)
                (s.yubiKey.loaded, s.yubiKey.used) = ([], [])
            },
            change("desk.sheet.ykmake.failed", make, end(.danger, "The key was not made", CardText.Keys.slotNotEmpty("9d").oneText), ends: ["an empty slot."], behind: { $0.yubiKey.loaded.insert("yk-ca") }),
            change("desk.sheet.ykload", .loadYubiKey, ends: ["3 wrong PINs."]) { $0.yubiKey.loaded = [] },
            change("desk.sheet.ykload.wrong", .loadYubiKey, end(.danger, "The YubiKey was not loaded", CardText.pin(.wrong).oneText, next: .tryAgain), ends: ["3 wrong PINs."]) { $0.yubiKey.loaded = [] },
            change("desk.sheet.ykload.blocked", .loadYubiKey, end(.danger, "The YubiKey was not loaded", CardText.pin(.blocked).oneText, command: CardText.pin(.blocked).command), ends: ["yourself in Terminal:"]) { $0.yubiKey.loaded = [] },
            change("desk.sheet.ykload.done", .loadYubiKey, end(.ok, "The YubiKey is loaded"), ends: ["is loaded"]),
        ]
    }
}
#endif
