import AgentSignCore
import SwiftUI

/// "Trust this host key", from the card of a request or from the history. It never approves the request.
struct TrustSheet: View {
    let key: HostKeyToTrust
    let requestEnded: Bool
    /// Only for a sample.
    var typed: String?
    var pasted: String?
    let trust: (String) throws -> Void
    let close: () -> Void

    var body: some View {
        FitSheet(CardText.Trust.title) {
            TrustForm(key, requestEnded: requestEnded, typed: typed, pasted: pasted, trust: save)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: close) } }
        }
    }

    private func save(_ name: String) -> String? {
        do { try trust(name) } catch { return "\(error)" }
        close()
        return nil
    }
}
