#if os(macOS)
import AgentSignCore
import SwiftUI

/// The rows about updates. They stand in the list of settings.
struct UpdatesPage: View {
    let fleet: FleetSnapshot
    let actions: DeskActions

    @ViewBuilder var body: some View {
        DeskRow {
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Install updates automatically", isOn: Binding(get: { fleet.automatic }, set: { actions.setAutomatic($0) })).toggleStyle(.switch)
                    .disabled(!fleet.canUpdate)
                Text("Checks the source every 6 hours. Builds a newer commit only when it follows the installed one and a trusted key signed it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Hairline()
        DeskRow {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(fleet.summary)
                    if let note = fleet.phoneNote { Text(note) }
                }
                .font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                if fleet.installable != nil {
                    Button("Install and restart") { actions.updateAll() }
                        .disabled(fleet.busy)
                }
                Button("Check for updates") { actions.check() }
                    .disabled(!fleet.canUpdate || fleet.busy)
            }
        }
    }
}
#endif
