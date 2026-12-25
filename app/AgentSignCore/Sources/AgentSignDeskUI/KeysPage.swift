#if os(macOS)
import AgentSignCore
import SwiftUI

/// What the page of the keys shows, as plain values.
struct KeyList: Equatable {
    enum Act: Equatable {
        case sheet(KeyAction)
        /// The ssh-agent shows the key already, so this needs no question.
        case add(String)

        var title: String {
            switch self {
            case .add: return "Add"
            case .sheet(.replaceMac): return "Replace…"
            case .sheet(.loadYubiKey): return "Load…"
            case .sheet: return "Make key…"
            }
        }
    }

    struct Row: Equatable, Identifiable {
        var id: String
        var level: StatusMark.Level
        var title: String
        var second: String?
        var act: Act?
        /// The row opens, and shows this key.
        var key: DeskSnapshot.KeyInfo?
        var command: String?
    }

    struct Group: Equatable, Identifiable {
        var title: String
        var rows: [Row]
        var id: String { title }
    }

    var groups: [Group]

    /// The rows that open.
    var openRows: [String] { groups.flatMap(\.rows).filter { $0.key != nil }.map(\.id) }

    static func row(_ name: String) -> String { "key.\(name)" }

    init(_ desk: DeskSnapshot) {
        groups = []
        let mac = desk.keys.filter(\.isEnclave), password = MacKeyProtection.password.text
        // A key from before the desk stored its protection says both, and gets a group of its own. The
        // login password comes last.
        let kinds = Set(mac.map(\.protection)).sorted { ($0 == password ? 1 : 0, $0) < ($1 == password ? 1 : 0, $1) }
        for protection in kinds {
            groups.append(Group(title: "This Mac, \(protection)", rows: mac.filter { $0.protection == protection }.map { k in
                if k.dead {
                    return Row(id: Self.row(k.name), level: .danger, title: Self.title(k.name), second: "\(k.name). Does not work: Touch ID was set up again.",
                               act: .sheet(.replaceMac(k.name)), key: k)
                }
                return Row(id: Self.row(k.name), level: .ok, title: Self.title(k.name),
                           second: k.name, key: k)
            }))
        }
        let held = desk.keys.filter { !$0.isEnclave }
        guard !held.isEmpty || desk.yubiKey.plugged else { return }
        let state = !desk.yubiKey.plugged ? "not plugged in" : desk.yubiKey.loaded.isEmpty ? "not loaded" : "plugged in"
        let rows = held.map { Self.yubiKeyRow($0, desk.yubiKey) }, more = Self.slots(desk)
        // A warning about the whole YubiKey stands over its keys.
        groups.append(Group(title: "YubiKey, \(state)", rows: desk.yubiKey.count > 1 ? more + rows : rows + more))
    }

    private static func yubiKeyRow(_ k: DeskSnapshot.KeyInfo, _ yk: DeskSnapshot.YubiKeyInfo) -> Row {
        let isReady = yk.plugged && yk.loaded.contains(k.name)
        // The title of the group says when it is not plugged in or not loaded.
        let state = isReady || !yk.plugged || yk.loaded.isEmpty ? "" : ". This YubiKey does not show it."
        return Row(id: row(k.name), level: isReady ? .ok : .off, title: title(k.name), second: k.name + state, key: k)
    }

    /// What the YubiKey could do more.
    private static func slots(_ desk: DeskSnapshot) -> [Row] {
        let yk = desk.yubiKey, free = desk.freeSlots
        if yk.count > 1 { return [Row(id: "slots.two", level: .notice, title: yk.long.title, second: yk.long.second)] }
        guard yk.plugged, !free.isEmpty else { return [] }
        if yk.loaded.isEmpty, !yk.isEmpty {
            let names = free.map(\.slot).formatted(.list(type: .and).locale(Locale(identifier: "en_GB")))
            return [Row(id: "slots.unknown", level: .off, title: "Load the YubiKey to see slot\(free.count == 1 ? "" : "s") \(names)", act: .sheet(.loadYubiKey))]
        }
        var out: [Row] = [], needsYkman = false
        for s in free {
            let title = Self.title(s.name, inSlot: true)
            if s.inAgent {
                out.append(Row(id: "slot.\(s.name)", level: .off, title: title, second: "Slot \(s.slot) has a key that Agent Sign does not use", act: .add(s.name)))
            } else if yk.used?.contains(s.name) == true {
                out.append(Row(id: "slot.\(s.name)", level: .off, title: title, second: "Slot \(s.slot) is not empty. Load the YubiKey to see its key.", act: .sheet(.loadYubiKey)))
            } else {
                needsYkman = yk.hasYkman == false
                out.append(Row(id: "slot.\(s.name)", level: .off, title: title, second: "Slot \(s.slot) is empty", act: needsYkman ? nil : .sheet(.createOnYubiKey(s.name))))
            }
        }
        if needsYkman { out.append(Row(id: "slots.ykman", level: .off, title: "Making keys needs ykman", command: "brew install ykman")) }
        return out
    }

    /// "Git signing key", "SSH login key, work", "YubiKey git key".
    static func title(_ name: String, inSlot: Bool = false) -> String {
        if let slot = KeyNames.yubiKeySlot(named: name) {
            if inSlot { return "\(slot.kind.shortLabel) key" }
            switch slot.kind {
            case .login: return "YubiKey login key"
            case .git: return "YubiKey git key"
            case .sshCA: return "YubiKey SSH access key"
            }
        }
        guard let kind = KeyNames.macKind(name) else { return name }
        let label = name.dropFirst("\(KeyNames.macPrefix)\(kind.rawValue)-".count)
        return "\(kind.shortLabel) key" + (label.isEmpty ? "" : ", \(label)")
    }
}

/// The keys of this Mac and of the YubiKey, and the sheets that change them.
struct KeysPage: View {
    @AppStorage(DeskSettings.allowYubiKeyDeleteKey) private var allowYubiKeyDelete = false
    @State private var sheet: KeyAction?
    let desk: DeskSnapshot
    let actions: DeskActions

    var body: some View {
        let list = KeyList(desk)
        DeskPage("Keys", rows: list.openRows) {
            if list.groups.isEmpty {
                EmptyPage(symbol: .key, title: "No keys yet", text: "Make a Mac key, or plug in a YubiKey.", button: "New Mac key…") { sheet = .newMac }
            }
            ForEach(list.groups) { g in
                DeskGroup(g.title) { DeskRows(g.rows) { $0.id } row: { row($0) } }
            }
            // An open sheet says it itself.
            if sheet == nil, let work = desk.keyWork {
                DeskGroup {
                    HStack(spacing: Theme.Size.leadGap) {
                        ProgressView().controlSize(.small).frame(width: Theme.Size.leadColumn)
                        Text(verbatim: work.text).textRole(.row)
                    }
                    .padding(Theme.rowPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if desk.keyWork == nil, let words = desk.keyMessage {
                DeskGroup("Last change") { LastChange(words: words) }
            }
        } action: {
            if !list.groups.isEmpty { Button { sheet = .newMac } label: { Label("New Mac key…", symbol: .add) }.disabled(desk.keyBusy) }
        }
        .sheet(item: $sheet) { a in
            KeySheet(action: a, desk: desk, actions: actions) { sheet = nil }
        }
    }

    private func run(_ act: KeyList.Act) {
        switch act {
        case .sheet(let a): sheet = a
        case .add(let name): Task { @MainActor in await actions.addFromYubiKey(name) }
        }
    }

    @ViewBuilder private func row(_ r: KeyList.Row) -> some View {
        if let key = r.key {
            OpenRow(r.id, copies: key.publicKey) { _ in
                RowLabel(r.title, r.second) { StatusMark(r.level) } trailing: {
                    if let act = r.act { RowButton.Room(title: act.title) }
                }
            } facts: {
                OpenFact("Fingerprint", key.fingerprint, mono: true, copies: true)
                OpenButtons {
                    CopyKeyButton(publicKey: key.publicKey)
                } destructive: {
                    if key.isEnclave {
                        DangerButton("Delete…") { sheet = .deleteMac(key.name) }.disabled(desk.keyBusy)
                    } else {
                        // The key can come back, so this is not red.
                        Button("Remove from Agent Sign…") { sheet = .removeYubiKey(key.name) }.disabled(desk.keyBusy)
                    }
                }
                if !key.isEnclave, key.slot != nil, allowYubiKeyDelete, desk.yubiKey.noDelete == nil {
                    OpenButtons {
                        EmptyView()
                    } destructive: {
                        deleteFromYubiKey(key).disabled(desk.keyBusy)
                    }
                }
            }
            .rowButton(r.act?.title, isOff: desk.keyBusy) { if let act = r.act { run(act) } }
        } else {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                HStack(spacing: Theme.Size.leadGap) {
                    RowLabel(r.title, r.second) { StatusMark(r.level) }.accessibilityElement(children: .combine)
                    if let act = r.act { RowButton(title: act.title) { run(act) }.disabled(desk.keyBusy) }
                }
                if let c = r.command { CommandRow(c).padding(.leading, Theme.Size.leadColumn + Theme.Size.leadGap) }
            }
            .padding(Theme.rowPadding)
            .frame(minHeight: Theme.Size.hitArea)
        }
    }

    private func deleteFromYubiKey(_ k: DeskSnapshot.KeyInfo) -> some View {
        DangerButton("Delete from YubiKey…") {
            // Finds the YubiKey and checks its key first, so the sheet can name both.
            Task { @MainActor in
                if let a = await actions.prepareDeleteFromYubiKey(k.name) { sheet = a }
            }
        }
    }
}

/// How the last change ended. A bad end is news, not a state, so it is a notice.
private struct LastChange: View {
    let words: Words

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            RowLabel(words.fact, words.sentence) {
                if words.tone == .ok { RowSymbol(.approved, color: Theme.Dot.ok) } else { StatusMark(.notice) }
            }
            .accessibilityElement(children: .combine)
            if let c = words.command { CommandRow(c).padding(.leading, Theme.Size.leadColumn + Theme.Size.leadGap) }
        }
        .padding(Theme.rowPadding)
    }
}
#endif
