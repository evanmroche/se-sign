import AgentSignCore
import SwiftUI
import UIKit

/// The home screen with the state of the app.
struct HomeView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        // Around the list: inside of it, a section in a TimelineView becomes one row.
        TimelineView(.periodic(from: .now, by: 1)) { t in
            HomePage(home: model.home(at: t.date), hasDemo: model.openDemo != nil, act: model.perform, open: open,
                     newKey: { model.screens.show(.newKey) })
        }
        .refreshable { await model.refresh() }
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
    var act: (HomeStatus.Action) -> Void = { _ in }
    /// Opens the card of a request, by the ID of its row.
    var open: (String) -> Void = { _ in }
    var newKey: () -> Void = {}

    var body: some View {
        List {
            Section { status }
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
                NavigationLink(value: Route.settings) { Image(.settings).foregroundStyle(Theme.Ink.link) }.accessibilityLabel("Settings")
            }
        }
    }

    private var status: some View {
        let s = home.status
        let buttons = s.buttons.filter { hasDemo || $0.action != .tryDemo }
        return StatusHeader(StatusMark.Level(s.tone), s.title, lines: [home.statusLine], text: s.text,
                            steps: buttons.map { b in .init(b.title) { act(b.action) } })
            .padding(.vertical, Theme.Space.xs)
    }

    @ViewBuilder private var waiting: some View {
        let rows = home.waitingRows
        if !rows.isEmpty || home.waitingText != nil {
            Section {
                if let text = home.waitingText { NameText(text).textRole(.value, color: Theme.Ink.secondary) }
                ForEach(rows) { r in
                    Button { open(r.id) } label: {
                        ListRow(lead: r.tone == .danger || r.tone == .notice ? .mark(r.tone) : .symbolName(r.symbol), title: r.act, second: r.second,
                                trailing: r.trailing, isStrong: !r.hasEnded, opens: !r.hasEnded)
                    }
                    .disabled(r.hasEnded)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: r.spoken))
                    .accessibilityAddTraits(r.hasEnded ? [] : .isButton)
                }
            } header: {
                ListHeader("Waiting")
            }
        }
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

    private var relays: some View {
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
                if home.canAddKey { Button(action: newKey) { ListRow(lead: .action(.add), title: "New key…") } }
            } header: {
                ListHeader("Keys")
            }
        }
    }
}

/// The request card in a sheet that opens exactly as tall as the card, so Approve and Deny
/// always show. It can still be dragged to full height.
struct CardSheet: View {
    @ObservedObject var controller: ApprovalController
    @State private var height: CGFloat = 0
    @State private var detent: PresentationDetent = .medium

    var body: some View {
        ScrollView {
            ApprovalCard(model: controller) { h in
                // The card's own padding leaves room for the drag indicator, so no extra space.
                let fit = ceil(h)
                guard abs(fit - height) > 1 else { return }
                height = fit
                // A sheet that the owner dragged to full height stays there.
                if detent != .large { detent = .height(fit) }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents(height > 0 ? [.height(height), .large] : [.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.background)
    }
}
