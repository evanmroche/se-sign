import AgentSignCore
import SwiftUI

/// "Trust this host key", over the card of the request. It never approves the request.
struct TrustSheet: View {
    @Environment(\.dismiss) private var dismiss
    let key: HostKeyToTrust
    let requestEnded: Bool
    /// Only for a sample.
    var typed: String?
    var pasted: String?
    let trust: (String) throws -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                TrustForm(key, requestEnded: requestEnded, typed: typed, pasted: pasted, trust: save)
                    .padding(.horizontal, Theme.Size.cardPadding)
                    .padding(.vertical, Theme.Space.m)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.cardPage)
            .navigationTitle(CardText.Trust.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
        .tint(Theme.Ink.link)
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.cardPage)
    }

    private func save(_ name: String) -> String? {
        do { try trust(name) } catch { return "\(error)" }
        dismiss()
        return nil
    }
}
