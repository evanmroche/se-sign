#if os(macOS)
import AgentSignCore
import SwiftUI

/// The trusted keys with one name.
struct DeskHost: Equatable, Identifiable {
    var name: String
    var keys: [DeskSnapshot.HostInfo]
    /// A login showed another key under this name, and the owner does not trust it. The newest one.
    var other: HostKeyToTrust?
    var id: String { name }
    var row: String { "host.\(name)" }

    /// By name. The history knows the keys that a login showed.
    static func all(_ desk: DeskSnapshot) -> [DeskHost] {
        let pins = Dictionary(desk.hosts.map { ($0.fingerprint, $0.name) }) { a, _ in a }
        var seen: [(host: Claim, key: String, relay: String)] = []
        for e in desk.history {
            guard case .request(let r) = e.content, let key = r.unknownHostKey, pins[key] == nil,
                  let host = r.claims.first(where: { $0.label == "Host" })?.value else { continue }
            seen.append((host, key, r.relay))
        }
        return Dictionary(grouping: desk.hosts, by: \.name).map { name, keys in
            let new = seen.first { HostName.same($0.host.text, name) }
            return DeskHost(name: name, keys: keys.sorted { $0.fingerprint < $1.fingerprint },
                            other: new.map { HostKeyToTrust(fingerprint: $0.key, relay: $0.relay, claimed: $0.host, pins: pins) })
        }
        .sorted { ($0.name.lowercased(), $0.name) < ($1.name.lowercased(), $1.name) }
    }

    var second: String? { keys.count > 1 ? "\(keys.count) keys" : nil }

    static func trusted(_ k: DeskSnapshot.HostInfo, _ time: ListTime) -> String {
        guard let d = k.trusted else { return "Trusted before this version" }
        let day = time.day(d)
        return "Trusted \(["Today", "Yesterday"].contains(day) ? day.lowercased() : day)" + (k.relay.map { ", on a request from \($0)" } ?? "")
    }
}

/// The hosts whose keys the owner named.
struct HostsPage: View {
    private enum Sheet: Identifiable {
        case rename(DeskHost), remove(DeskHost), trust(HostKeyToTrust)
        var id: String {
            switch self {
            case .rename(let h): return "rename.\(h.name)"
            case .remove(let h): return "remove.\(h.name)"
            case .trust(let k): return "trust.\(k.fingerprint)"
            }
        }
    }

    @Environment(\.now) private var now
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @State private var sheet: Sheet?
    let desk: DeskSnapshot
    let actions: DeskActions

    var body: some View {
        let hosts = DeskHost.all(desk), time = ListTime(now: now(), locale: locale, timeZone: timeZone)
        DeskPage("Trusted hosts", rows: hosts.map(\.row)) {
            if hosts.isEmpty {
                EmptyPage(symbol: .trustedHost, title: HostsModel.empty.fact, text: HostsModel.empty.sentence ?? "")
            } else {
                DeskGroup { DeskRows(hosts) { $0.row } row: { row($0, time) } }
            }
        }
        .sheet(item: $sheet) { s in
            switch s {
            case .rename(let h): RenameHostSheet(host: h, desk: desk, rename: actions.renameHost) { sheet = nil }
            case .remove(let h): RemoveHostSheet(host: h, remove: actions.removeHost) { sheet = nil }
            case .trust(let k): TrustSheet(key: k, actions: actions) { sheet = nil }
            }
        }
    }

    private func row(_ h: DeskHost, _ time: ListTime) -> some View {
        OpenRow(h.row, copies: h.keys.map(\.fingerprint).joined(separator: "\n")) { _ in
            RowLabel(h.name, h.second) { RowSymbol(.trustedHost) }
        } facts: {
            ForEach(h.keys) { k in
                OpenFact("Host key", k.fingerprint, second: DeskHost.trusted(k, time), mono: true, copies: true)
            }
            OpenButtons {
                Button("Rename…") { sheet = .rename(h) }
                if let other = h.other { Button("Trust another key…") { sheet = .trust(other) } }
            } destructive: {
                DangerButton("Remove…") { sheet = .remove(h) }
            }
        }
    }
}

/// A new name for a host that the owner trusts. Every later card says it.
struct RenameHostSheet: View {
    let host: DeskHost
    let desk: DeskSnapshot
    let rename: @MainActor ([String], String) -> String?
    let close: () -> Void
    @State private var typed: String
    @State private var problem: String?

    init(host: DeskHost, desk: DeskSnapshot, typed: String? = nil, rename: @escaping @MainActor ([String], String) -> String?, close: @escaping () -> Void) {
        self.host = host
        self.desk = desk
        self.rename = rename
        self.close = close
        _typed = State(initialValue: typed ?? host.name)
    }

    var body: some View {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines), mine = host.keys.map(\.fingerprint)
        let pins = Dictionary(desk.hosts.filter { !mine.contains($0.fingerprint) }.map { ($0.fingerprint, $0.name) }) { a, _ in a }
        let choice = HostName.choice(name, pins: pins)
        DeskSheet("Rename \(host.name)") {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                FormField(CardText.Trust.field, text: $typed)
                if let problem {
                    FieldNote(problem, isError: true)
                } else if let note = CardText.Trust.note(choice, typed: name) {
                    if note.tone == .notice { NoticeNote(text: note.fact) } else { FieldNote(note.fact, isError: true) }
                }
            }
            // As in the sheet that trusts a key: a name that looks like another one gets no blue button.
            SheetButtons("Rename", isReady: choice.mayTrust && name != host.name, isMain: !isNear(choice), run: {
                problem = rename(mine, name)
                if problem == nil { close() }
            }, cancel: close)
        }
        .onChange(of: typed) { problem = nil }
    }

    private func isNear(_ c: HostName.Choice) -> Bool { if case .near = c { return true } else { return false } }
}

struct RemoveHostSheet: View {
    @Environment(\.now) private var now
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    let host: DeskHost
    let remove: @MainActor ([String]) -> String?
    let close: () -> Void
    /// The one key to remove. nil: all.
    @State private var only: String?
    @State private var problem: String?

    var body: some View {
        let time = ListTime(now: now(), locale: locale, timeZone: timeZone)
        DeskSheet("Remove \(host.name)?", only == nil ? "The next login to it shows as an unknown host."
            : "A login with this key then shows as an unknown host. The other \(host.keys.count == 2 ? "key stays" : "keys stay") trusted.") {
            if host.keys.count > 1 {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    RadioRow(isOn: only == nil, choose: { only = nil }) { Text(verbatim: all).textRole(.row) }
                    ForEach(host.keys) { k in
                        RadioRow(isOn: only == k.fingerprint, choose: { only = k.fingerprint }) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Only this key").textRole(.row)
                                NameText(DeskHost.trusted(k, time)).textRole(.note)
                                MachineText(k.fingerprint)
                            }
                        }
                    }
                }
            }
            if let problem { FieldNote(problem, isError: true) }
            SheetButtons(only == nil && host.keys.count > 1 ? all : "Remove", isDestructive: true, run: {
                problem = remove(only.map { [$0] } ?? host.keys.map(\.fingerprint))
                if problem == nil { close() }
            }, cancel: close)
        }
    }

    private var all: String { host.keys.count == 2 ? "Remove both keys" : "Remove all \(host.keys.count) keys" }
}
#endif
