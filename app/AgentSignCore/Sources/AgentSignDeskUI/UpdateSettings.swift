#if os(macOS)
import AgentSignCore
import SwiftUI

/// The group Updates of the settings. The only place with these two switches.
struct UpdateSettings: View {
    let fleet: FleetSnapshot
    let actions: DeskActions

    var body: some View {
        Section {
            SettingSwitch("Check for updates automatically", on: Binding { fleet.checksByItself } set: { actions.setChecks($0) })
            SettingSwitch("Install updates automatically", FleetText.automatic(fleet), on: Binding { fleet.checksByItself && fleet.automatic } set: { actions.setAutomatic($0) })
                .disabled(!fleet.checksByItself)
        } header: {
            Text("Updates").textRole(.groupHeader)
        }
        .disabled(!fleet.canUpdate)
    }
}
#endif
