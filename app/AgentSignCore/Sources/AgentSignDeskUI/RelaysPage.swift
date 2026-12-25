#if os(macOS)
import AgentSignCore
import SwiftUI

/// The paired relays.
struct RelaysPage: View {
    let desk: DeskSnapshot
    @EnvironmentObject private var navigation: DeskNavigation
    @AppStorage(DeskSettings.showDetailsKey) private var showDetails = false

    var body: some View {
        DeskSection { relays }
    }

    @ViewBuilder private var relays: some View {
        if desk.relays.isEmpty {
            DeskRow { Text("No relays paired. Run agent-sign-desk pair.").foregroundStyle(.secondary) }
        }
        ForEach(Array(desk.relays.enumerated()), id: \.element.id) { i, r in
            if i > 0 { Hairline() }
            DeskRow {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        StatusDot(r.color)
                        Text(r.name).fontWeight(.medium)
                        Spacer(minLength: 0)
                        Text(r.reachText).font(.callout).foregroundStyle(.secondary)
                    }
                    if showDetails || navigation.open.contains(DeskNavigation.relayRow(r.rk)) {
                        MonoLine(text: r.url)
                        MonoLine(text: "rk \(r.rk)", copies: r.rk)
                    }
                }
            }
        }
    }
}
#endif
