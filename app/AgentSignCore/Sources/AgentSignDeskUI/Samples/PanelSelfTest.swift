#if os(macOS) && DEBUG
import AgentSignCore
import SwiftUI

/// The real panel, with a button that must be off.
final class PanelSelfTest: SampleSet {
    override var samples: [Sample] {
        [
            Sample("selftest.panel", .panel, ends: ["ENDPANEL"]) {
                VStack(alignment: .leading, spacing: Theme.Space.l) {
                    Text("The floating panel").textRole(.act)
                    SecureField("YubiKey PIN", text: .constant("")).textFieldStyle(.roundedBorder)
                    HStack {
                        Button("Deny") {}.accessibilityIdentifier(SampleState.denyID)
                        Button("Approve") {}.accessibilityIdentifier(SampleState.approveID).disabled(true)
                    }
                    .controlSize(.extraLarge)
                    Text("ENDPANEL").textRole(.note)
                }
                .padding(Theme.Size.cardPadding)
                .frame(width: Theme.Size.smallPanelWidth, alignment: .leading)
                .background(Theme.cardPage, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            },
        ]
    }
}
#endif
