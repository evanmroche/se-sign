#if os(macOS) && DEBUG
import AgentSignCore
import SwiftUI

/// The sheets of a key change, over the window.
final class KeySheetSamples: SampleSet {
    override var samples: [Sample] {
        [
            sheet("desk.sheet.newmackey") { NewMacKeySheet(existing: ["mac-git"], actions: DeskActions(), onClose: {}) },
            sheet("desk.sheet.delete") { KeyActionSheet(action: .deleteMac("mac-login"), actions: DeskActions(), onClose: {}) },
        ]
    }

    private func sheet<V: View>(_ id: String, @ViewBuilder _ content: @escaping () -> V) -> Sample {
        Sample(id, .window(Theme.Desk.window.width, Theme.Desk.window.height)) {
            DeskWindowView(model: DeskModel(.sampleReady), navigation: DeskNavigation(.keys)).sheet(isPresented: .constant(true), content: content)
        }
    }
}
#endif
