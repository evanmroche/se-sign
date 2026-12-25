#if DEBUG && targetEnvironment(simulator)
import SwiftUI

private typealias R = SampleRequest

/// States that only the iPhone has. `DeskCardSamples` has those of the Mac.
final class DeviceCardSamples: SampleSet {
    override var samples: [Sample] {
        [
            .card("phase.faceid.canceled") { SampleCard(R.commit(), left: 26) },
            .card("refused.unpaired", ends: ["Open Agent Sign"]) { SampleCard(nil, .notPaired) },
        ]
    }
}
#endif
