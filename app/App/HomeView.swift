import AgentSignCore
import SwiftUI
import UIKit

/// The home screen with the state of the app.
struct HomeView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        // Around the list: inside of it, a section in a TimelineView becomes one row.
        TimelineView(.periodic(from: .now, by: 1)) { t in
            HomePage(home: model.home(at: t.date), hasDemo: model.openDemo != nil, note: model.demoWasStopped ? DemoView.stopped : nil, act: model.perform, open: open,
                     newKey: { model.screens.show(.newKey) })
        }
        .refreshable { await model.refresh() }
        .onDisappear { model.demoWasStopped = false }
    }

    private func open(_ id: String) {
        if let r = model.engine.waiting.open.first(where: { $0.id == id }) { model.open(r) }
    }
}

/// Is it working, does something wait, and what is the next step? The order never changes, so a new
/// request moves nothing that stands over it.
struct HomePage: View {
    let home: HomeSnapshot
    var hasDemo = false
    /// One gray line under the status.
    var note: String?
    var act: (HomeStatus.Action) -> Void = { _ in }
    /// Opens the card of a request, by the ID of its row.
    var open: (String) -> Void = { _ in }
    var newKey: () -> Void = {}

    var body: some View {
        List {
            Section { status } footer: {
                if let note { NameText(note).textRole(.note) }
            }
            waiting
            access
            relays
            keys
            Section {
                NavigationLink(value: Route.hosts) { ListRow(lead: .symbol(.trustedHost), title: "Trusted hosts", trailing: "\(home.trustedHosts)") }
                NavigationLink(value: Route.history) { ListRow(lead: .symbol(.history), title: "History", trailing: "\(home.historyEntries)") }
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.top, Theme.Space.s, for: .scrollContent)
        .navigationTitle("Agent Sign")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: Route.settings) { Icon(.settings, .bar, color: Theme.Ink.link) }.accessibilityLabel("Settings")
            }
        }
    }

    private var status: some View {
        let s = home.status
        let buttons = s.buttons.filter { hasDemo || $0.action != .tryDemo }
        return StatusHeader(StatusMark.Level(s.tone), s.title, text: s.text,
                            steps: buttons.map { b in .init(b.title) { act(b.action) } })
            .padding(.vertical, Theme.Space.xs)
    }

    @ViewBuilder private var waiting: some View {
        let rows = home.waitingRows.filter { !$0.hasEnded }, ended = home.waitingRows.filter(\.hasEnded)
        if !rows.isEmpty || home.waitingText != nil {
            Section {
                if let text = home.waitingText { NameText(text).textRole(.value, color: Theme.Ink.secondary) }
                ForEach(rows) { r in
                    Button { open(r.id) } label: { row(r, r.tone == .danger || r.tone == .notice ? .mark(r.tone) : .symbolName(r.symbol)) }
                        .accessibilityAddTraits(.isButton)
                }
            } header: {
                ListHeader("Waiting")
            }
        }
        // For a moment, so that the owner sees what became of a request.
        if !ended.isEmpty {
            Section { ForEach(ended) { r in row(r, .symbolName(r.symbol)) } } header: { ListHeader("Just ended") }
        }
    }

    private func row(_ r: HomeSnapshot.WaitingRow, _ lead: ListRow.Lead) -> some View {
        ListRow(lead: lead, title: r.act, second: r.second, trailing: r.trailing, isStrong: !r.hasEnded, opens: !r.hasEnded)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: r.spoken))
    }

    /// Nothing here can cancel an access, so a row has no button.
    @ViewBuilder private var access: some View {
        let rows = home.accessRows
        if let first = rows.first {
            Section {
                ForEach(rows) { a in
                    ListRow(lead: .symbol(.access), title: a.title, second: a.second, trailing: a.left).accessibilityElement(children: .combine)
                }
                if home.accessFooter == nil {
                    NavigationLink(value: Route.unexpected(.request(rk: first.rk, rid: first.rid))) {
                        ListRow(lead: .none, title: HomeSnapshot.accessHelpLink)
                    }
                }
            } header: {
                ListHeader("SSH access")
            } footer: {
                if let f = home.accessFooter {
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        NameText(f.fact).textRole(.note)
                        if let c = f.command { CommandRow(c) }
                    }
                }
            }
        }
    }

    /// With no relay, the status has the button.
    @ViewBuilder private var relays: some View {
        if !home.relays.isEmpty || home.status.id != "home.norelay" { relaySection }
    }

    private var relaySection: some View {
        Section {
            ForEach(home.relayRows) { r in
                NavigationLink(value: Route.relay(r.id)) { ListRow(lead: .mark(r.tone), title: r.name, second: r.text) }
            }
            Button { act(.pair) } label: { ListRow(lead: .action(.add), title: "Pair a relay") }
        } header: {
            ListHeader("Relays")
        }
    }

    @ViewBuilder private var keys: some View {
        let rows = home.keyRows
        if !rows.isEmpty {
            Section {
                ForEach(rows) { k in
                    NavigationLink(value: Route.key(k.id)) {
                        ListRow(lead: k.text == nil ? .symbol(k.symbol) : .mark(k.tone), title: k.name, second: k.text)
                    }
                }
                if let text = home.installText, home.status.id != "home.install" {
                    NavigationLink(value: Route.installKeys) { ListRow(lead: .mark(.notice), title: "Install the keys", second: text) }
                }
                if home.canAddKey { Button(action: newKey) { ListRow(lead: .action(.add), title: "New key…") } }
            } header: {
                ListHeader("Keys")
            }
        }
    }
}
