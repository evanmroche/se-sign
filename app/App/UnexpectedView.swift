import AgentSignCore
import SwiftUI

/// `Did not expect this?`
struct UnexpectedView: View {
    @EnvironmentObject private var model: AppModel
    let which: Route.Unexpected

    var body: some View {
        if let (entry, relay, rk) = found {
            UnexpectedPage(help: UnexpectedHelp(entry?.request, relay: relay, rk: rk), count: RequestsToday(Store.entries, rk: rk, now: Date()),
                           details: entry.map { CardText.export([$0]) }, isPaired: Store.relay(rk: rk) != nil, isRemoving: model.engine.removing.contains(rk)) {
                Task { if let r = Store.relay(rk: rk) { await model.remove(r) } }
            }
        } else {
            EmptyPage(symbol: .history, words: Words(.plain, "This entry is gone"))
        }
    }

    private var found: (HistoryEntry?, relay: String, rk: String)? {
        switch which {
        case .entry(let id): return Store.entries.first { $0.id == id }.flatMap { e in e.request.map { (e, $0.relay, $0.rk) } }
        case .request(let rk, let rid):
            if let e = Store.entries.first(where: { $0.request?.id == rid && $0.request?.rk == rk }), let r = e.request { return (e, r.relay, rk) }
            // The request is still open, or it ended while nobody looked.
            return Store.relay(rk: rk).map { (nil, $0.name, rk) }
        }
    }
}

struct UnexpectedPage: View {
    let help: UnexpectedHelp
    let count: RequestsToday
    let details: String?
    /// False: the relay is gone already.
    var isPaired = true
    var isRemoving = false
    @State var asks = false
    let remove: () -> Void

    var body: some View {
        PageList(title: "Help", isInline: true) {
            Section {
                BareRow {
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        NameText(UnexpectedHelp.title).textRole(.act).accessibilityAddTraits(.isHeader)
                        NameText(help.first).textRole(.value, color: Theme.Ink.secondary)
                    }
                }
            }
            Section { ForEach(Array(help.steps.enumerated()), id: \.offset) { StepRow(number: $0.offset + 1, step: $0.element) } }
            if !help.claims.isEmpty { Section { ClaimsRow(claims: help.claims, relay: help.relay) } }
            Section {
                NavigationLink(value: Route.requests(help.rk)) {
                    ListRow(lead: .symbol(.requests), title: "Other requests from \(help.relay)", second: count.text)
                }
                if let details { CopyDetailsRow(details: details) }
            }
            if isPaired {
                Section {
                    ActionRow(isRemoving ? "Removing" : "Remove \(help.relay)…", isDestructive: true) { asks = true }.disabled(isRemoving)
                } footer: {
                    ListFooter(help.removeFooter)
                }
            }
        }
        .modifier(RemoveQuestion(words: RelayPageModel.removeQuestion(help.relay), isAsking: $asks, remove: remove))
    }
}

/// `Set up a server`: three short pages, and each one links to the next.
struct ServerSetupView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View { ServerSetupPages(setup: ServerSetup(relay: model.engine.relays.first?.name, accessKey: Keys.sshLine(.sshCA))) }
}

struct ServerSetupPages: View {
    let setup: ServerSetup
    @State var shown = 0

    var body: some View {
        let page = setup.pages[shown]
        ScrollViewReader { scroll in
            PageList(title: "Set up a server", isInline: true) {
                Section {
                    BareRow {
                        VStack(alignment: .leading, spacing: Theme.Space.s) {
                            NameText(page.title).textRole(.act).accessibilityAddTraits(.isHeader)
                            NameText(page.text).textRole(.value, color: Theme.Ink.secondary)
                        }
                    }
                    .id("top")
                }
                Section { ForEach(Array(page.steps.enumerated()), id: \.offset) { StepRow(number: $0.offset + 1, step: $0.element) } }
                Section {
                    if shown + 1 < setup.pages.count { ActionRow("Next: \(setup.pages[shown + 1].title)") { shown += 1 } }
                    if shown > 0 { ActionRow("Back to: \(setup.pages[shown - 1].title)") { shown -= 1 } }
                }
            }
            .onChange(of: shown) { scroll.scrollTo("top", anchor: .top) }
        }
    }
}
