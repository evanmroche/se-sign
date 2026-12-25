#if DEBUG && targetEnvironment(simulator)
import AgentSignCore
import SwiftUI

/// The screens of the app as they are now.
final class PhoneSamples: SampleSet {
    override var samples: [Sample] {
        [
            // A new simulator app has no key and no relay, so the real model shows this state.
            Sample("home.nokeys") { HomeView().environmentObject(AppModel()) },
            Sample("sheet.newkey") {
                HomeView().environmentObject(AppModel())
                    .sheet(isPresented: .constant(true)) { NewKeySheet().environmentObject(AppModel()) }
            },
        ]
    }
}
#endif
