#if os(macOS)
import AgentSignCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// What this Mac did, the newest first, in groups by day. A request opens in place.
struct HistoryPage: View {
    @Environment(\.now) private var now
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    let history: [HistoryEntry]
    /// The whole history as text.
    let export: @MainActor () -> String

    var body: some View {
        let time = ListTime(now: now(), locale: locale, timeZone: timeZone)
        DeskPage("History", rows: history.filter(\.isRequest).map { DeskNavigation.historyRow($0.id) }) {
            if history.isEmpty {
                EmptyPage(symbol: .history, title: "No requests yet", text: "Requests show here after you answer them, or when they expire.")
            }
            ForEach(time.days(history)) { day in
                DeskGroup(day.name) {
                    DeskRows(day.entries) { DeskNavigation.historyRow($0.id) } row: { EntryRow(entry: $0, time: time) }
                }
            }
        } action: {
            if !history.isEmpty { Button("Export…", action: save) }
        }
    }

    private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "Agent Sign history.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try Data(export().utf8).write(to: url, options: .atomic)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

extension HistoryEntry {
    /// Only a request has something to open.
    var isRequest: Bool {
        if case .request = content { return true }
        return false
    }
}

private struct EntryRow: View {
    let entry: HistoryEntry
    let time: ListTime

    var body: some View {
        if case .request(let r) = entry.content {
            OpenRow(DeskNavigation.historyRow(entry.id), copies: details) { isOpen in
                HistoryRow(entry, time: time.clock(entry.date), withKey: true, isOpen: isOpen)
            } facts: {
                // A refusal says it in the row already.
                if let why = r.reason, r.result != .refused { OpenFact("Reason", CutText(why).shown) }
                let checked = [r.signedRow, r.from].compactMap { $0 } + r.checked
                ForEach(checked.indices, id: \.self) { i in
                    let row = checked[i]
                    OpenFact(row.label, row.value.whole, second: row.second, mono: row.mono, copies: row.mono)
                }
                OpenClaims(relay: r.relay, rows: r.claims)
            }
            .contextMenu { Button("Copy details") { DeskPasteboard.copy(details) } }
        } else {
            HistoryRow(entry, time: time.clock(entry.date))
                // The times stand under each other, also with no chevron.
                .padding(.trailing, Theme.Desk.chevron)
                .padding(Theme.rowPadding)
                .frame(minHeight: Theme.Size.hitArea)
                .accessibilityElement(children: .combine)
                .contextMenu { Button("Copy details") { DeskPasteboard.copy(details) } }
        }
    }

    private var details: String { CardText.export([entry], withKey: true) }
}
#endif
