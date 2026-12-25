#if os(macOS)
import AgentSignCore
import SwiftUI

/// Trusts a host key that a login showed before. The form is the one of the card.
struct TrustSheet: View {
    let key: HostKeyToTrust
    let actions: DeskActions
    let close: () -> Void

    var body: some View {
        TrustForm(key, trust: { name in
            let problem = actions.trustHost(key.fingerprint, name, key.relay)
            if problem == nil { close() }
            return problem
        }, cancel: close)
        .modifier(SheetSize())
    }
}
#endif
