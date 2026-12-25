#if os(macOS)
import AgentSignCore
import SwiftUI

/// The hosts whose keys the owner named. The window does not show this page yet.
struct HostsPage: View {
    let desk: DeskSnapshot

    var body: some View {
        DeskSection("Trusted hosts") {
            ForEach(Array(desk.hosts.enumerated()), id: \.element.id) { i, h in
                if i > 0 { Hairline() }
                DeskRow {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: h.name).fontWeight(.medium)
                        MonoLine(text: h.fingerprint)
                    }
                }
            }
        }
    }
}
#endif
