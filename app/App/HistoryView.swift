import AgentSignCore
import CoreTransferable
import SwiftUI
import UIKit

/// The history of this iPhone, or the requests of one relay.
struct HistoryView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    var rk: String?

    var body: some View {
        HistoryPage(title: rk == nil ? "History" : "Requests",
                    page: HistoryPageModel(Store.entries, rk: rk, time: ListTime(now: Date(), locale: locale, timeZone: timeZone)))
    }
}

struct HistoryPage: View {
    @Environment(\.now) private var now
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    var title = "History"
    let page: HistoryPageModel

    var body: some View {
        let time = ListTime(now: now(), locale: locale, timeZone: timeZone)
        PageList(title: title) {
            ForEach(page.groups) { g in
                Section {
                    ForEach(g.entries) { e in
                        if e.request != nil {
                            NavigationLink(value: Route.entry(e.id)) { row(e, time.clock(e.date)) }
                        } else {
                            row(e, g.isOld ? "" : time.clock(e.date))
                        }
                    }
                } header: {
                    ListHeader(g.name)
                }
            }
        }
        .overlay { if page.entries.isEmpty { EmptyPage(symbol: .history, words: HistoryPageModel.empty) } }
        .toolbar {
            if !page.entries.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: HistoryText(entries: page.entries), preview: SharePreview("Agent Sign history"))
                }
            }
        }
    }

    private func row(_ e: HistoryEntry, _ time: String) -> some View {
        HistoryRow(e, time: time).accessibilityElement(children: .combine)
    }
}

/// The text is made when the owner shares it, not each time the page draws.
private struct HistoryText: Transferable {
    let entries: [HistoryEntry]
    static var transferRepresentation: some TransferRepresentation { ProxyRepresentation { CardText.export($0.entries) } }
}

struct EntryView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @State private var trusts: HostKeyToTrust?
    let id: UUID

    var body: some View {
        if let e = Store.entries.first(where: { $0.id == id }),
           let page = EntryPageModel(e, trusted: Set(Store.hosts.names.keys), time: ListTime(now: Date(), locale: locale, timeZone: timeZone)) {
            EntryPage(page: page, help: .unexpected(.entry(id)), details: CardText.export([e])) {
                trusts = page.unknownHostKey.map {
                    HostKeyToTrust(fingerprint: $0, relay: page.relay, claimed: page.claims.first { $0.label == "Host" }?.value, pins: Store.hosts.names)
                }
            }
            .sheet(item: $trusts) { key in
                FitSheet(CardText.Trust.title) {
                    TrustForm(key, requestEnded: true) { name in
                        do { try Store.trust(key.fingerprint, as: name, relay: key.relay) } catch { return "\(error)" }
                        trusts = nil
                        model.objectWillChange.send()
                        return nil
                    }
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { trusts = nil } } }
                }
            }
        } else {
            // The oldest entries go when new ones come.
            EmptyPage(symbol: .history, words: Words(.plain, "This entry is gone"))
        }
    }
}

/// One request, as the card showed it, and how it ended.
struct EntryPage: View {
    let page: EntryPageModel
    let help: Route
    /// Everything as text.
    let details: String
    /// Nil: nothing to trust, so no row.
    var trust: (() -> Void)?

    var body: some View {
        PageList(title: "Request", isInline: true) {
            BareSection { NameText(page.act).textRole(.act).accessibilityAddTraits(.isHeader) }
            Section {
                HistoryResultRow(page: page)
                if let why = page.reason { NameText(why).textRole(.value) }
                if let id = page.signed {
                    HStack(spacing: 0) {
                        FactRow(id, isOpen: true)
                        CopyButton(id.value.whole, name: "the ID of the \(id.label.lowercased())")
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: Theme.Space.xs, bottom: 0, trailing: Theme.Space.xs))
                }
            }
            ForEach(page.groups) { g in
                Section {
                    ForEach(g.rows, id: \.label) { row in
                        FactRow(row, isOpen: true)
                            .listRowInsets(EdgeInsets(top: 0, leading: Theme.Space.xs, bottom: 0, trailing: Theme.Space.xs))
                            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] + Theme.rowPadding.leading }
                    }
                } header: {
                    ListHeader(g.title)
                }
            }
            if !page.claims.isEmpty { ClaimsSection(claims: page.claims, relay: page.relay) }
            Section {
                NavigationLink(value: help) { ListRow(lead: .symbol(.unknown), title: CardText.unexpectedLink) }
                if page.unknownHostKey != nil, let trust {
                    Button(action: trust) { ListRow(lead: .symbol(.trustedHost), title: CardText.trustLink, opens: true) }
                }
                CopyDetailsRow(details: details)
            }
        }
    }
}

private struct HistoryResultRow: View {
    let page: EntryPageModel

    var body: some View {
        RowLabel(page.result, page.second) { RowSymbol(page.symbol, color: page.tone.dot) }
            .accessibilityElement(children: .combine)
    }
}

/// Copies the whole entry, and says so for a moment.
struct CopyDetailsRow: View {
    let details: String
    @State private var copies = 0
    @State private var copied = false

    var body: some View {
        ActionRow(copied ? "Copied" : "Copy details", copied ? .copied : .copy) {
            UIPasteboard.general.string = details
            copies += 1
        }
        .task(id: copies) {
            guard copies > 0 else { return }
            copied = true
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }
}
