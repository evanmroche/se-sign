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
        PageList(title: "Trusted hosts") {
            if !page.rows.isEmpty {
                Section {
                    ForEach(page.rows) { row in
                        NavigationLink(value: Route.host(row.name)) { ListRow(lead: .none, title: row.name, second: row.second) }
                    }
                } footer: {
                    ListFooter(HostsModel.footer)
                }
            }
        }
        .overlay { if page.rows.isEmpty { EmptyPage(symbol: .trustedHost, words: HostsModel.empty) } }
    }
}

/// What a page says when it has no rows.
struct EmptyPage: View {
    let symbol: Symbols
    let words: Words

    var body: some View {
        ContentUnavailableView {
            Label(words.fact, symbol: symbol)
        } description: {
            Text(verbatim: words.sentence ?? "")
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
            HostPage(page: HostPageModel(row, hosts)) { gone in
                model.removeHosts(gone)
                if gone.count == row.fingerprints.count { model.path.removeAll { $0 == .host(name) } }
            }
        }
    }
}

struct HostPage: View {
    let page: HostPageModel
    @State var asks = false
    /// Gets the fingerprints.
    let remove: ([String]) -> Void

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
                }
            } header: {
                ListHeader("Host keys")
            } footer: {
                ListFooter(HostPageModel.footer.fact)
            }
            if let command = HostPageModel.footer.command {
                Section { BareRow { CommandRow(command) }.listRowInsets(EdgeInsets()) }
                    .listSectionSpacing(Theme.Space.s)
            }
            Section {
                NavigationLink(value: Route.renameHost(page.name)) { NameText("Rename…").textRole(.row, color: Theme.Ink.link) }
                ActionRow("Remove…", isDestructive: true) { asks = true }
            }
        }
        .alert(Text(verbatim: page.removeQuestion.fact), isPresented: $asks) {
            Button(removeAll, role: .destructive) { remove(page.keys.map(\.fingerprint)) }
            if page.keys.count > 1 {
                ForEach(page.keys) { k in Button("Remove \(k.fingerprint.prefix(15))…", role: .destructive) { remove([k.fingerprint]) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: page.removeQuestion.sentence ?? "")
        }
    }

    private var removeAll: String {
        switch page.keys.count {
        case 1: return "Remove"
        case 2: return "Remove both keys"
        default: return "Remove all \(page.keys.count) keys"
        }
    }
}

struct RenameHostView: View {
    @EnvironmentObject private var model: AppModel
    let name: String

    var body: some View {
        let mine = Set(Store.hosts.names.filter { $0.value == name }.keys)
        RenamePage(name: name, pins: Store.hosts.names.filter { !mine.contains($0.key) }) { new in
            do {
                try model.renameHost(Array(mine), to: new)
                // The pages under this one are about the old name.
                model.path = [.hosts, .host(new)]
                return nil
            } catch {
                return "\(error)"
            }
        }
    }
}

/// A new name for a host that the owner trusts. Every later card says it.
struct RenamePage: View {
    let name: String
    /// The other trusted keys: fingerprint to name.
    let pins: [String: String]
    @State var typed = ""
    @State private var problem: String?
    let save: (String) -> String?

    var body: some View {
        let new = typed.trimmingCharacters(in: .whitespacesAndNewlines), choice = HostName.choice(new, pins: pins)
        FormPage(title: "Rename \(name)") {
            FormField(CardText.Trust.field, text: $typed)
            if let problem {
                FieldNote(problem, isError: true)
            } else if let note = CardText.Trust.note(choice, typed: new) {
                FieldNote(note.fact, isError: note.tone == .danger)
            } else {
                FieldNote(CardText.Trust.effect)
            }
            SheetButton("Rename", isReady: choice.mayTrust && new != name) { problem = save(new) }
        }
        .onAppear { if typed.isEmpty { typed = name } }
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
