#if os(macOS)
import AgentSignCore
import SwiftUI

/// The group Updates of the settings. The only place with these two switches.
struct UpdateSettings: View {
    let fleet: FleetSnapshot
    let actions: DeskActions

    var body: some View {
        Section {
            Toggle(isOn: Binding { fleet.checksByItself } set: { actions.setChecks($0) }) {
                Text("Check for updates automatically").textRole(.row)
            }
            Toggle(isOn: Binding { fleet.checksByItself && fleet.automatic } set: { actions.setAutomatic($0) }) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Install updates automatically").textRole(.row)
                    if let text = FleetText.automatic(fleet) { NameText(text).textRole(.note) }
                }
            }
            .disabled(!fleet.checksByItself)
        } header: {
            Text("Updates").textRole(.groupHeader)
        }
        .tint(Theme.Switch.on)
        .disabled(!fleet.canUpdate)
    }
}
#endif
