#if os(macOS)
import AgentSignCore
import SwiftUI

/// The last requests, the newest first.
struct HistoryPage: View {
    let desk: DeskSnapshot
    @AppStorage(DeskSettings.showDetailsKey) private var showDetails = false

    var body: some View {
        DeskSection("Recent requests") { recent }
    }

    @ViewBuilder private var recent: some View {
        let items = Array(desk.recent.suffix(showDetails ? DeskSnapshot.maxRecent : 10).reversed())
        if items.isEmpty {
            DeskRow { Text("No requests yet.").foregroundStyle(.secondary) }
        }
        ForEach(Array(items.enumerated()), id: \.element.id) { i, r in
            if i > 0 { Hairline() }
            DeskRow {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    StatusDot(r.color)
                    Text(showDetails ? r.line : r.summary)
                        .font(showDetails ? .system(.callout, design: .monospaced) : .callout)
                        .lineLimit(showDetails ? nil : 1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(r.timeText).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}
#endif
