#if os(macOS)
import AgentSignCore
import AppKit
import SwiftUI

/// What the overview says first. Every trouble comes before a waiting request: the request has its
/// own card.
struct DeskStatus: Equatable {
    enum Step: Equatable {
        case tryAgain, pairAgain, setUp, showKeys, showFile(String)

        var title: String {
            switch self {
            case .tryAgain: return "Try again"
            case .pairAgain: return "Pair again…"
            case .setUp: return "Set up…"
            case .showKeys: return "Show keys"
            case .showFile: return "Show in Finder"
            }
        }
    }

    var level: StatusMark.Level?
    var title: String
    var lines: [String] = []
    var text: String?
    var step: Step?

    init(_ desk: DeskSnapshot, time: ListTime) {
        let away = desk.relays.filter { $0.reachable == false }
        let all = desk.relays.count, waiting = desk.waiting.count
        if let path = desk.unreadableFile {
            self.init(level: .danger, title: "Agent Sign cannot read its files",
                      text: "\((path as NSString).abbreviatingWithTildeInPath). Nothing was changed.", step: .showFile(path))
            return
        }
        if all == 0 {
            self.init(level: .off, title: "Pair a relay", text: "A relay sends requests to this Mac.", step: .setUp)
            return
        }
        if desk.keys.contains(where: \.dead) {
            self.init(level: .danger, title: "The Mac keys no longer work", text: "Touch ID was set up again on this Mac.", step: .showKeys)
        } else if let r = desk.relays.first(where: \.unpaired) {
            self.init(level: .danger, title: "Pair \(r.name) again", text: "\(r.name) no longer knows this Mac.", step: .pairAgain)
        } else if away.count > 1, away.count == all {
            self.init(level: .notice, title: "Cannot reach your relays", text: "Is Tailscale on?", step: .tryAgain)
        } else if let r = away.first {
            let last = r.lastAnswer.map { "Last answer \(time.moment($0)). " } ?? ""
            self.init(level: .notice, title: "Cannot reach \(r.name)", text: "\(last)Is Tailscale on, and is \(r.name) awake?", step: .tryAgain)
        } else if !desk.polled {
            self.init(level: .checking, title: "Starting")
        } else if waiting > 0 {
            self.init(level: nil, title: waiting == 1 ? "1 request waits" : "\(waiting) requests wait")
        } else {
            self.init(level: .ok, title: "Ready")
        }
        var relays = away.isEmpty ? "\(all)" : "\(all - away.count) of \(all)"
        relays += all == 1 ? " relay" : " relays"
        if desk.keys.contains(where: { !$0.isEnclave }) { relays += desk.yubiKey.plugged ? ", YubiKey plugged in" : ", YubiKey not plugged in" }
        lines = [relays]
        if level == .ok, desk.fleet.release == .current, desk.fleet.parts.allSatisfy({ $0.state == .current }), !desk.fleet.version.isEmpty {
            lines.append("Everything is up to date (\(desk.fleet.version))")
        }
    }

    private init(level: StatusMark.Level?, title: String, text: String? = nil, step: Step? = nil) {
        (self.level, self.title, self.text, self.step) = (level, title, text, step)
    }
}

/// Is the desk working, what waits, what is open, and what came last.
struct OverviewPage: View {
    @AppStorage(DeskSettings.setupSkippedKey) private var skipped = false
    let desk: DeskSnapshot
    let actions: DeskActions

    var body: some View {
        // A file that cannot be read can be the list of the relays, so that comes first.
        if desk.relays.isEmpty, desk.unreadableFile == nil, !skipped {
            SetupPage(desk: desk, actions: actions)
        } else {
            StatusPage(desk: desk, actions: actions)
        }
    }
}

private struct StatusPage: View {
    @EnvironmentObject private var navigation: DeskNavigation
    @Environment(\.now) private var now
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    /// The help about open SSH access, after the first times.
    @State private var showsHelp = false
    /// For a moment after "Try again", so that a click shows something also when nothing changes.
    @State private var asking = false
    let desk: DeskSnapshot
    let actions: DeskActions

    private static let latest = 5
    /// So often the whole help stands under an open SSH access.
    private static let helpTimes = 3

    var body: some View {
        // The time left: seconds for a request, minutes for SSH access.
        TimelineView(.periodic(from: .now, by: desk.waiting.isEmpty ? 20 : 1)) { _ in
            let time = ListTime(now: now(), locale: locale, timeZone: timeZone)
            let access = desk.access.filter { $0.until > now() }
            let latest = Array(desk.history.lazy.filter(\.isRequest).prefix(Self.latest))
            DeskPage(desk.device, rows: latest.map { Self.row($0) }) {
                DeskGroup { status(DeskStatus(desk, time: time)) }
                if !desk.waiting.isEmpty { DeskGroup("Waiting") { waiting } }
                if !access.isEmpty {
                    DeskGroup("SSH access") {
                        DeskRows(access) { "access.\($0.id)" } row: { a in
                            RowLabel("\(a.relay) can log in", "New logins until \(time.clock(a.until))") { RowSymbol(.access) } trailing: {
                                Text(verbatim: time.left(until: a.until)).textRole(.note).monospacedDigit()
                            }
                            .padding(Theme.rowPadding)
                            .accessibilityElement(children: .combine)
                        }
                        Hairline()
                        accessHelp(access).padding(Theme.Space.m)
                    }
                }
                if desk.unreadableFile == nil || !latest.isEmpty {
                    DeskGroup("Latest requests") {
                        if latest.isEmpty { Text("No requests yet").textRole(.note).padding(Theme.rowPadding) }
                        DeskRows(latest) { Self.row($0) } row: { e in
                            ActiveRow(id: Self.row(e), copies: CardText.export([e], withKey: true)) {
                                navigation.go(.entry(e.id))
                            } label: {
                                HistoryRow(e, time: time.short(e.date), withKey: true)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func row(_ e: HistoryEntry) -> String { "latest.\(e.id)" }

    private func status(_ s: DeskStatus) -> some View {
        StatusHeader(asking ? .checking : s.level, s.title, lines: s.lines, text: s.text, steps: s.step.map { step in [.init(step.title) { run(step) }] } ?? [])
            .padding(Theme.Space.m)
    }

    private func run(_ step: DeskStatus.Step) {
        switch step {
        case .tryAgain:
            actions.tryAgain()
            asking = true
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                asking = false
            }
        case .pairAgain: actions.showPairing()
        case .setUp: navigation.go(.setup)
        case .showKeys: navigation.go(.keys)
        case .showFile(let path): NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
    }

    /// The card answers a request. These rows only say what waits, and the first one shows its card.
    private var waiting: some View {
        DeskRows(desk.waiting) { "waiting.\($0.id)" } row: { r in
            let left = DeskMenu.secondsLeft(r.expires, now()), isFirst = r.id == desk.waiting.first?.id
            HStack(spacing: Theme.Space.s) {
                RowLabel(r.act, [r.relay, r.note].compactMap { $0 }.joined(separator: ", ")) { mark(r) } trailing: {
                    Text(verbatim: "\(left) s").textRole(.note).monospacedDigit()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: "\(r.act), \([r.relay, r.note].compactMap { $0 }.joined(separator: ", ")), \(left) seconds left"))
                if isFirst {
                    Button("Show request") { actions.showRequest() }.buttonStyle(.borderedProminent).tint(Theme.Fill.accent)
                }
            }
            .padding(Theme.rowPadding)
        }
    }

    @ViewBuilder private func mark(_ r: DeskSnapshot.Waiting) -> some View {
        switch r.level {
        case .routine: RowSymbol(CardText.symbol(r.kind))
        case .notice, .noticeWithSwitch: StatusMark(.notice)
        case .high, .refused: StatusMark(.danger)
        }
    }

    @ViewBuilder private func accessHelp(_ access: [DeskSnapshot.Access]) -> some View {
        let given = desk.history.filter { if case .request(let r) = $0.content { return r.kind == .access && r.result == .approved } else { return false } }.count
        if given <= Self.helpTimes || showsHelp {
            let relays = access.map(\.relay).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                NameText("To close the normal connection now, run this on \(relays.formatted(.list(type: .and))). It does not cancel the approval.").textRole(.note)
                CommandRow("agent-sign-lock")
            }
        } else {
            Button("How to stop it…") { showsHelp = true }
                .buttonStyle(PressStyle())
                .textRole(.value, color: Theme.Ink.link)
        }
    }
}

// MARK: - The first start

/// The window before the first pairing: keys, a relay, and a look at the card. Nothing is made before
/// the owner clicks, and every step can wait.
private struct SetupPage: View {
    @EnvironmentObject private var navigation: DeskNavigation
    @AppStorage(DeskSettings.setupSkippedKey) private var skipped = false
    @AppStorage(DeskSettings.soundKey) private var sound = true
    @State private var asksForPassword = false
    let desk: DeskSnapshot
    let actions: DeskActions

    var body: some View {
        DeskPage("Set up Agent Sign Desk") {
            DeskGroup {
                if desk.keys.isEmpty {
                    SetupStep(.now(1), "Make or add keys", keysText) { choices }
                } else {
                    SetupStep(.done, "Make or add keys", desk.keysMade) {
                        if !yubiKeySlots.isEmpty { yubiKeyButton }
                    }
                }
                Hairline()
                if desk.keys.isEmpty {
                    SetupStep(.later(2), "Pair a relay", "This Mac needs at least one key first.")
                } else {
                    SetupStep(.now(2), "Pair a relay", "On your server, run:") {
                        CommandRow("sudo agent-sign pair")
                        Text("Then paste the link.").textRole(.value, color: Theme.Ink.secondary)
                        Button("Pair a relay…") { actions.showPairing() }.buttonStyle(.borderedProminent).tint(Theme.Fill.accent)
                    }
                }
                Hairline()
                SetupStep(.later(3), "Try it", "See the card before the first real request. The sample signs nothing.") {
                    Button("Show sample") { actions.showSample() }
                    Toggle("Play a sound for a request", isOn: $sound).toggleStyle(.checkbox).tint(Theme.Fill.accent).textRole(.value)
                }
            }
        } action: {
            Button("Skip") { skipped = true }.help("The overview and the menu open this again.")
        }
        .alert("Make keys that the login password guards?", isPresented: $asksForPassword) {
            Button("Use the login password") { make(allowPassword: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Anyone who knows the password can use them, for the whole life of the keys.")
        }
    }

    /// The login and the git key that this YubiKey could add.
    private var yubiKeySlots: [DeskSnapshot.SlotInfo] {
        guard desk.yubiKey.count == 1 else { return [] }
        return desk.freeSlots.filter { $0.name != "yk-ca" }
    }

    private var keysText: String {
        let mac: String
        switch desk.macKeyTrouble {
        case .noEnclave?: mac = "This Mac has no Secure Enclave. A YubiKey works."
        case .touchID(let why)?, .other(let why)?: mac = why
        case nil: mac = "Mac keys never leave this Mac, and Touch ID signs with them. YubiKey keys sign with a touch."
        }
        return desk.yubiKey.plugged ? mac : mac + " To use a YubiKey, plug it in."
    }

    @ViewBuilder private var choices: some View {
        HStack(spacing: Theme.Space.s) {
            switch desk.macKeyTrouble {
            case .noEnclave?: EmptyView()
            case .touchID?:
                Button("Try again") { make(allowPassword: false) }
                Button("Use the login password…") { asksForPassword = true }
            case .other?: Button("Try again") { make(allowPassword: false) }
            case nil: Button("Make Mac keys") { make(allowPassword: false) }.buttonStyle(.borderedProminent).tint(Theme.Fill.accent)
            }
            if !yubiKeySlots.isEmpty { yubiKeyButton }
        }
        .disabled(desk.keyBusy)
        if let message = desk.keyMessage { Text(verbatim: message).textRole(.note).fixedSize(horizontal: false, vertical: true) }
    }

    @ViewBuilder private var yubiKeyButton: some View {
        let loaded = yubiKeySlots.filter(\.inAgent)
        if loaded.isEmpty {
            // The page of the keys has a button for each slot, and asks for the PIN.
            Button("Make keys on the YubiKey…") { navigation.go(.keys) }
        } else {
            Button("Add the keys on this YubiKey") {
                Task { @MainActor in for s in loaded { await actions.addFromYubiKey(s.name) } }
            }
            .disabled(desk.keyBusy)
        }
    }

    private func make(allowPassword: Bool) { Task { @MainActor in await actions.makeMacKeys(allowPassword) } }
}

private extension DeskSnapshot {
    /// The names of the keys, and what signs with them.
    var keysMade: String {
        let mac = keys.filter(\.isEnclave), names = keys.map(\.name).formatted(.list(type: .and))
        if mac.isEmpty { return "\(names). A touch signs with them." }
        guard mac.count == keys.count else { return "\(names)." }
        return "\(names). \(mac[0].protection == MacKeyProtection.password.text ? "The login password" : "Touch ID") signs with them."
    }
}

private struct SetupStep<More: View>: View {
    enum Mark {
        case done, now(Int), later(Int)
    }

    private let mark: Mark
    private let title: String
    private let text: String
    private let more: More

    init(_ mark: Mark, _ title: String, _ text: String, @ViewBuilder more: () -> More) {
        self.mark = mark
        self.title = title
        self.text = text
        self.more = more()
    }

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.m) {
            drawnMark.frame(width: Theme.Space.xl, height: Theme.Space.xl)
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).textRole(.resultTitle)
                    Text(verbatim: text).textRole(.value, color: Theme.Ink.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                more
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Theme.Space.m)
    }

    @ViewBuilder private var drawnMark: some View {
        switch mark {
        case .done:
            Image(.approved).resizable().scaledToFit().foregroundStyle(Theme.Dot.ok).accessibilityLabel("Done")
        case .now(let n):
            number(n, color: Theme.Fill.onStrong).background(Theme.Fill.strong, in: Circle())
        case .later(let n):
            number(n, color: Theme.Ink.secondary).overlay(Circle().strokeBorder(Theme.Dot.idle, lineWidth: 1.5))
        }
    }

    private func number(_ n: Int, color: Color) -> some View {
        Text(verbatim: "\(n)").textRole(.kind, color: color).frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel("Step \(n)")
    }
}

private extension SetupStep where More == EmptyView {
    init(_ mark: Mark, _ title: String, _ text: String) { self.init(mark, title, text) { EmptyView() } }
}
#endif
