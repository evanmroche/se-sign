import AgentSignCore
import SwiftUI
import UIKit

struct HostsView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View { HostsPage(page: HostsModel(Store.hosts)) }
}

struct HostsPage: View {
    let page: HostsModel

    var body: some View {
        PageList(title: "Trusted hosts", empty: page.rows.isEmpty ? (.trustedHost, HostsModel.empty) : nil) {
            if !page.rows.isEmpty {
                Section {
                    ForEach(page.rows) { row in
                        NavigationLink(value: Route.host(row.name)) { ListRow(lead: .symbol(.trustedHost), title: row.name, second: row.second) }
                    }
                }
            }
        }
    }
}

/// What a page says when it has no rows.
struct EmptyPage: View {
    let symbol: Symbols
    let words: Words

    var body: some View {
        ContentUnavailableView {
            Label(words.fact, symbol: symbol, in: .empty)
        } description: {
            if let s = words.sentence { Text(verbatim: s).foregroundStyle(Theme.Ink.secondary) }
        }
    }
}

/// One trusted host with its keys.
struct HostView: View {
    @EnvironmentObject private var model: AppModel
    let name: String

    var body: some View {
        let hosts = Store.hosts
        if let row = HostsModel(hosts).rows.first(where: { $0.name == name }) {
            HostPage(page: HostPageModel(row, hosts), rename: { model.screens.show(.renameHost(name)) }, remove: { model.screens.show(.removeHost(name)) })
        }
    }
}

struct HostPage: View {
    let page: HostPageModel
    let rename: () -> Void
    let remove: () -> Void

    var body: some View {
        PageList(title: page.name) {
            Section {
                ForEach(page.keys) { k in
                    VStack(alignment: .leading, spacing: 2) {
                        MachineText(k.fingerprint).foregroundStyle(Theme.Ink.primary)
                        NameText(k.text).textRole(.note)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .contextMenu { Button("Copy") { UIPasteboard.general.string = k.fingerprint } }
                    .speaks("Host key, \(k.fingerprint), \(k.text)")
                }
            } header: {
                ListHeader("Host keys")
            } footer: {
                ListFooter(HostPageModel.footer.fact)
            }
            if let command = HostPageModel.footer.command {
                BareSection(insets: EdgeInsets()) { CommandRow(command) }
            }
            Section {
                ActionRow("Rename…", action: rename)
                ActionRow("Remove…", isDestructive: true, action: remove)
            }
        }
    }
}

struct RenameHostSheet: View {
    @EnvironmentObject private var model: AppModel
    let name: String

    var body: some View {
        let mine = Store.hosts.names.filter { $0.value == name }.map(\.key)
        RenameForm(name: name, pins: Store.hosts.names.filter { $0.value != name }, typed: name) { new in
            do { try model.renameHost(mine, to: new) } catch { return "\(error)" }
            // The page under this sheet is about the old name.
            if let i = model.path.firstIndex(of: .host(name)) { model.path[i] = .host(new) }
            model.closeSheet()
            return nil
        } cancel: {
            model.closeSheet()
        }
    }
}

/// A new name for a host that the owner trusts. Every later card says it.
struct RenameForm: View {
    let name: String
    /// The other trusted keys: fingerprint to name.
    let pins: [String: String]
    @State var typed: String
    @State private var problem: String?
    let save: (String) -> String?
    let cancel: () -> Void

    var body: some View {
        let new = typed.trimmingCharacters(in: .whitespacesAndNewlines), choice = HostName.choice(new, pins: pins)
        FitSheet("Rename \(name)") {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    FormField(CardText.Trust.field, text: $typed, isPlain: true)
                    if let problem {
                        FieldNote(problem, isError: true)
                    } else if let note = CardText.Trust.note(choice, typed: new) {
                        FieldNote(note.fact, isError: note.tone == .danger)
                    }
                }
                SheetButtons("Rename", isReady: choice.mayTrust && new != name, run: { problem = save(new) }, cancel: cancel)
            }
        }
        .onChange(of: typed) { problem = nil }
    }
}

struct RemoveHostSheet: View {
    @EnvironmentObject private var model: AppModel
    let name: String

    var body: some View {
        let hosts = Store.hosts
        if let row = HostsModel(hosts).rows.first(where: { $0.name == name }) {
            RemoveHostForm(page: HostPageModel(row, hosts)) { gone in
                model.removeHosts(gone)
                if gone.count == row.fingerprints.count { model.path.removeAll { $0 == .host(name) } }
                model.closeSheet()
            } cancel: {
                model.closeSheet()
            }
        }
    }
}

/// Which keys of a host go. Each key shows whole, because the owner picks one by it.
struct RemoveHostForm: View {
    let page: HostPageModel
    /// The one key to remove. Nil: all.
    @State var only: String?
    /// Gets the fingerprints.
    let remove: ([String]) -> Void
    let cancel: () -> Void

    var body: some View {
        let all = page.keys.map(\.fingerprint)
        FitSheet("Remove host") {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    NameText(page.removeQuestion.fact).textRole(.act).accessibilityAddTraits(.isHeader)
                    if let s = page.removeQuestion.sentence { NameText(s).textRole(.value, color: Theme.Ink.secondary) }
                }
                VStack(spacing: 0) {
                    if all.count > 1 { choice(allTitle, nil, nil) }
                    ForEach(page.keys) { k in
                        if all.count > 1 { Hairline(inset: Theme.Space.l) }
                        choice(all.count > 1 ? "Only this key" : "Host key", k, k.fingerprint)
                    }
                }
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
                SheetButtons(all.count == 1 ? "Remove" : only == nil ? allTitle : "Remove this key", isDestructive: true,
                             run: { remove(only.map { [$0] } ?? all) }, cancel: cancel)
            }
        }
    }

    private var allTitle: String { page.keys.count == 2 ? "Remove both keys" : "Remove all \(page.keys.count) keys" }

    /// With one key there is nothing to pick, so the row is only text.
    private func choice(_ title: String, _ key: HostPageModel.Key?, _ value: String?) -> some View {
        let isPicked = page.keys.count > 1 && only == value
        return Button { only = value } label: {
            HStack(spacing: Theme.Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    NameText(title).textRole(.row)
                    if let key {
                        MachineText(key.fingerprint).foregroundStyle(Theme.Ink.primary)
                        NameText(key.text).textRole(.note)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Icon(.copied, .button, color: Theme.Ink.link).opacity(isPicked ? 1 : 0).accessibilityHidden(true)
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.rowPadding.top)
        }
        .buttonStyle(PressStyle())
        .allowsHitTesting(page.keys.count > 1)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isPicked ? .isSelected : [])
    }
}

/// A page with one field and its button.
struct FormPage<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) { content }
                .padding(Theme.Size.cardPadding)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .navigationTitle(Text(verbatim: title))
        .navigationBarTitleDisplayMode(.inline)
        .tint(Theme.Ink.link)
    }
}
