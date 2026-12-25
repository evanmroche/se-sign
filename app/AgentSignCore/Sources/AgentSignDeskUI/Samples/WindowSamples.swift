#if os(macOS) && DEBUG
import AgentSignCore
import Foundation
import SwiftUI

/// Invented data for the window and the menu. Start from `ready`, and change what the state is about.
extension DeskSnapshot {
    static let sampleEmpty = DeskSnapshot(device: "mac-desk", version: "1.4.0", polled: true,
                                          fleet: FleetSnapshot(release: .current, version: "1.4.0"))

    static var sampleReady: DeskSnapshot {
        var s = sampleEmpty
        s.relays = [
            RelayInfo(name: "build-vm", url: "https://build-vm.example.com", rk: "Zk3vX0aBcD1eF2gH", reachable: true),
            RelayInfo(name: "lab-vm", url: "https://lab-vm.example.com", rk: "Qm8nP4rStU5vW6xY", reachable: true, viaLocal: true),
        ]
        s.keys = [
            KeyInfo(name: "mac-login", fingerprint: "SHA256:q3Zx8kP1mNw2vR7tYb5cL0dF4gH6jK9sA1eU3iO8pQc", isEnclave: true),
            KeyInfo(name: "yk-git", fingerprint: "SHA256:b7Tn2wE5rXy9uI1oP3aS6dF8gH0jK4lZ2xC5vB7nM9q", isEnclave: false),
        ]
        s.yubiKey = YubiKeyInfo(count: 1, loaded: ["yk-git"], serial: "12345678", hasYkman: true)
        s.hosts = ["backup", "db-02", "web-01"].enumerated().map { HostInfo(fingerprint: "SHA256:\($0)m3v8Kq1rT5yUeWx0aBcDfGhJkLmNpQsTuVwXyZ24", name: $1) }
        s.history = [
            .sample(3, "Sign commit “Fix the pod timer drift”", .approved, kind: .commit, key: "yk-git"),
            .sample(10, "Log in to web-01 as deploy", .approvedOn("iPhone")),
            .sampleUnknownHost,
            .sample(30, "Git commit", .refused, reason: "Refused: the message does not match", kind: .commit),
            .sample(39, "Log in to web-01 as deploy", .noTouch, key: "yk-login"),
            .sample(51, "Sign commit “Add health checks”", .noAnswer, kind: .commit),
        ]
        return s
    }
}

extension HistoryEntry {
    static func sample(_ minutes: Double, _ act: String, _ result: Result, reason: String? = nil, kind: RequestKind = .login, key: String = "mac-git",
                       relay: String = "build-vm", checked: [CheckedRow] = [CheckedRow("User", "deploy")], claims: [ClaimRow] = []) -> HistoryEntry {
        let end = Sample.now.addingTimeInterval(-60 * minutes)
        let review = Review(method: key, status: .approvable, kindLabel: "", icon: "", verb: "", title: "", rows: [], body: [], unknownHostKey: nil, relayName: relay)
        let json = #"{"id":"r","relay":"","rk":"","state":"approved","created":0,"expires":0,"key":"\#(key)","public_key":"","data":""}"#
        let request = try! JSONDecoder().decode(SignRequest.self, from: Data(json.utf8))
        let from = Relay(name: relay, url: URL(string: "https://\(relay).example.com")!, key: "")
        var e = HistoryEntry(date: end, review, request: request, relay: from, result: result, asked: end, words: .mac)
        if case .request(var r) = e.content {
            (r.act, r.reason, r.kind, r.checked, r.claims) = (act, reason, kind, checked, claims)
            r.from = CheckedRow("From", "ops on \(relay)")
            e.content = .request(r)
        }
        return e
    }

    static let sampleUnknownHost = sample(21, "Log in to an unknown host as root", .denied, checked: [
        CheckedRow("User", "root"), CheckedRow("Host key", "SHA256:Zm3v8Kq1rT5yUeWx0aBcDfGhJkLmNpQsTuVwXyZ2469", mono: true),
    ], claims: [ClaimRow.agent(sampleOrigin), ClaimRow("Host", Claim("db-02")!), ClaimRow.steps(sampleOrigin)].compactMap { $0 })

    static let sampleOrigin = Origin(["zsh", "claude", "bash", "ssh"].compactMap { Claim($0) })
}

/// The pages Overview and History, and the first start.
final class WindowSamples: SampleSet {
    override var samples: [Sample] { overview + setup + history }

    private var overview: [Sample] {
        [
            page("desk.starting") { s in
                s.polled = false
                for i in s.relays.indices { s.relays[i].reachable = nil }
            },
            page("desk.ready", ends: ["Ready"]) { _ in },
            page("desk.waiting", ends: ["pod timer drift"]) { s in
                s.waiting = [
                    // The one that ends first is the first.
                    .init(id: "r1", relay: "build-vm", act: "Log in to an unknown host as root", expires: Sample.now.addingTimeInterval(44), kind: .login, level: .high,
                          note: "unknown host key"),
                    .init(id: "r2", relay: "lab-vm", act: "Sign commit “Fix the pod timer drift”", expires: Sample.now.addingTimeInterval(51), kind: .commit),
                ]
            },
            page("desk.oneoffline", ends: ["build-vm awake?"]) { s in
                s.relays[0].reachable = false
                s.relays[0].lastAnswer = Sample.now.addingTimeInterval(-29 * 60)
            },
            page("desk.alloffline", ends: ["the VPN on?"]) { s in
                for i in s.relays.indices { s.relays[i].reachable = false }
            },
            page("desk.unpaired", ends: ["knows this Mac."]) { s in
                s.relays[1].reachable = false
                s.relays[1].unpaired = true
            },
            page("desk.keys.dead", ends: ["again on this Mac."]) { $0.keys[0].dead = true },
            page("desk.files", ends: ["Nothing was changed."]) { s in
                s.unreadableFile = "/Users/ada/.config/agent-sign/desk/relays.json"
                s.relays = []
            },
            page("desk.access", ends: ["How to stop it..."]) { $0.access = [.init(id: "a1", relay: "build-vm", until: Sample.now.addingTimeInterval(900))] },
        ]
    }

    private var setup: [Sample] {
        func first(_ s: inout DeskSnapshot) {
            s.relays = []
            s.history = []
            s.hosts = []
            s.keys = []
        }
        func macKeys(_ s: inout DeskSnapshot) {
            first(&s)
            s.yubiKey = .init()
            s.keys = ["mac-login", "mac-git"].map { .init(name: $0, fingerprint: "SHA256:x", isEnclave: true) }
        }
        func setup(_ id: String, skips: [SetupProgress.Step] = [], tried: Bool = false, ends: [String], _ change: @escaping (inout DeskSnapshot) -> Void) -> Sample {
            var on = [DeskSettings.setupKey: true, DeskSettings.setupTriedKey: tried, DeskSettings.soundKey: true]
            for s in skips { on[DeskSettings.setupSkipKey(s)] = true }
            return page(id, on: on, ends: ends, change)
        }
        let last = "Connect your agent"
        return [
            setup("desk.norelay", ends: [last]) { s in
                first(&s)
                s.yubiKey = .init(count: 1, loaded: ["yk-git", "yk-login"], hasYkman: true)
            },
            setup("desk.norelay.notouchid", ends: ["plug it in.", last]) { s in
                first(&s)
                s.yubiKey = .init()
                s.macKeyTrouble = .touchID(DeskKeyRules.touchIDProblem(-6))
            },
            setup("desk.norelay.noenclave", ends: ["uses the YubiKey.", last]) { s in
                first(&s)
                s.macKeyTrouble = .noEnclave
            },
            setup("desk.norelay.emptyyubikey", ends: ["one command in Terminal.", last]) { s in
                first(&s)
                s.yubiKey = .init(count: 1, serial: "12345678", hasYkman: true, used: [])
            },
            setup("desk.setup.relay", ends: ["Install it first...", "link that it shows.", last], macKeys),
            setup("desk.setup.try", ends: ["for a request"]) { s in
                macKeys(&s)
                s.relays = [DeskSnapshot.sampleReady.relays[0]]
            },
            setup("desk.setup.agent", tried: true, ends: ["Show the commands..."]) { s in
                macKeys(&s)
                s.relays = [DeskSnapshot.sampleReady.relays[0]]
            },
            setup("desk.setup.noagent", skips: [.agent], tried: true, ends: ["you connect your agent.", "Show the commands..."]) { s in
                macKeys(&s)
                s.relays = [DeskSnapshot.sampleReady.relays[0]]
            },
            setup("desk.setup.done", tried: true, ends: ["close this window."]) { s in
                macKeys(&s)
                s.relays = [DeskSnapshot.sampleReady.relays[0]]
                s.history = [.sample(60, "Sign commit “Test”", .approved)]
            },
            // The owner skipped the pairing and ended the setup: the overview offers it again.
            page("desk.setup.skipped", ends: ["Set up..."], macKeys),
            // Opened again: the sample was seen before, and the keys are still missing.
            setup("desk.setup.again", tried: true, ends: ["plug it in."]) { s in
                macKeys(&s)
                s.keys = []
            },
        ]
    }

    private var history: [Sample] {
        let results: [HistoryEntry.Result] = [
            .approved, .approvedOn("iPhone"), .denied, .deniedOn("iPhone"), .expired, .refused, .notConfirmed, .notKnown, .failed, .ended,
            .noTouch, .noAnswer, .noYubiKey, .noMorePINs, .notFetched, .leftTo("iPhone"),
        ]
        let events: [HistoryEntry.Content] = [
            .event(.paired, "lab-vm"), .event(.removedRelay, "old-vm"), .event(.trusted, "db-02"), .event(.removedHost, "db-01"), .event(.madeKey, "mac-git"),
            .event(.deletedKey, "mac-git-work"), .oldLine("2026-12-20 10:15 build-vm git signature: approved"),
        ]
        var kinds = results.enumerated().map { HistoryEntry.sample(Double($0) * 4, "Log in to web-01 as deploy", $1, key: "yk-login") }
        kinds += events.enumerated().map { HistoryEntry(date: Sample.now.addingTimeInterval(-86_400 - 900 * Double($0)), $1) }
        let long = "Sign commit “Move the retry of the upload queue into its own worker, so that a slow disk does not hold up the poll, and log each try with its age”"
        let many = (0..<500).map { i -> HistoryEntry in
            let isCommit = i % 7 == 1
            return .sample(Double(i) * 47, isCommit ? long : "Log in to web-01 as deploy", i % 5 == 0 ? .denied : .approved, kind: isCommit ? .commit : .login,
                           key: isCommit ? "mac-git" : "mac-login")
        }
        return [
            page("desk.history", .history, open: [DeskNavigation.historyRow(HistoryEntry.sampleUnknownHost.id)], ends: ["ops on build-vm"]) { _ in },
            page("desk.history.empty", .history, ends: ["No requests yet"]) { $0.history = [] },
            // As high as the list, so that every kind shows.
            Sample("desk.history.kinds", .window(Theme.Desk.window.width, 1200), ends: ["signature: approved"]) { Self.window(.history) { $0.history = kinds } },
            page("desk.history.500", .history, ends: []) { $0.history = many },
        ]
    }

    /// For a look at another size: AGENT_SIGN_SAMPLE_SIZE=680x440.
    static let size: CGSize = {
        let parts = (ProcessInfo.processInfo.environment["AGENT_SIGN_SAMPLE_SIZE"] ?? "").split(separator: "x").compactMap { Double($0) }
        return parts.count == 2 ? CGSize(width: parts[0], height: parts[1]) : Theme.Desk.window
    }()

    private func page(_ id: String, _ tab: DeskTab = .overview, open: Set<String> = [], on: [String: Bool] = [:], ends: [String] = [], _ change: @escaping (inout DeskSnapshot) -> Void) -> Sample {
        Sample(id, .window(Self.size.width, Self.size.height), settings: on, ends: ends) { Self.window(tab, open: open, change) }
    }

    private static func window(_ tab: DeskTab, open: Set<String> = [], _ change: (inout DeskSnapshot) -> Void) -> DeskWindowView {
        var s = DeskSnapshot.sampleReady
        change(&s)
        return DeskWindowView(model: DeskModel(s), navigation: DeskNavigation(tab, open: open))
    }
}
#endif
