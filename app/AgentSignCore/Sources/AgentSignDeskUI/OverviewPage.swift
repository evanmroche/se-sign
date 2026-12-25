#if os(macOS)
import AgentSignCore
import SwiftUI

/// The name of this Mac and the status of the desk.
struct OverviewPage: View {
    let desk: DeskSnapshot
    @AppStorage(DeskSettings.showDetailsKey) private var showDetails = false

    var body: some View {
        let status = desk.status
        return HStack(spacing: 12) {
            DeskTile(size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(desk.device).font(.title3.weight(.semibold))
                HStack(spacing: 6) {
                    StatusDot(status.level.color)
                    Text(status.text).font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            DetailsToggle(on: $showDetails)
        }
    }
}
#endif
