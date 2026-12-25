#if DEBUG && targetEnvironment(simulator)
import AgentSignCore
import SwiftUI

/// The card in the app, the sheet that trusts a host key, and the card of a relay that is not paired.
final class RequestSamples: SampleSet {
    override var samples: [Sample] {
        func trust(_ id: String, pins: [String] = [], typed: String? = nil, pasted: String? = nil, ended: Bool = false, ends: [String] = []) -> Sample {
            Sample(id, ends: ends) {
                OverHome { TrustSheet(key: SampleController.hostKey(pins: pins), requestEnded: ended, typed: typed, pasted: pasted) { _ in } }
            }
        }
        return [
            Sample("card.sheet", ends: ["Approve commit", "home screen"]) { OverHome { RequestSheet(controller: SampleController.make(.commit)) } },
            // The room on a screen of 375 x 667.
            Sample("card.sheet.small", ends: ["Approve login"]) { OverHome { RequestSheet(controller: SampleController.make(.unknownHost), room: 635) } },
            Sample("refused.unpaired", ends: ["Open Agent Sign"]) {
                NoRequestCard(isLocked: false) {}
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                    .padding(.horizontal, Theme.Space.l)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.Fill.neutral)
            },
            Sample("banner.unpairedtap", ends: ["Close"]) {
                NavigationStack { HomePage(home: SampleHome.home()) }.tint(Theme.Ink.link)
                    .sheet(isPresented: .constant(true)) { FitSheet { NoticePage(words: PhoneText.notPaired, button: "Pair a relay…", run: {}, close: {}) } }
            },
            trust("sheet.trust", ends: ["db-02"]),
            trust("sheet.trust.typed", typed: "db-02", ends: ["no warning"]),
            trust("sheet.trust.near", pins: ["web-01"], typed: "web-0l", ends: ["each letter"]),
            trust("sheet.trust.second", pins: ["web-01"], typed: "web-01", ends: ["second key for it"]),
            trust("sheet.trust.same", typed: "db-02", pasted: SampleController.hostKey().fingerprint, ends: ["the same key"]),
            trust("sheet.trust.wrong", typed: "db-02", pasted: SampleController.otherFingerprint, ends: ["Do not trust it"]),
            trust("sheet.trust.ended", typed: "db-02", ended: true, ends: ["still trust this key"]),
            trust("sheet.trust.badname", typed: "db 02", ends: ["underscore only"]),
        ]
    }
}

private struct OverHome<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @StateObject private var model = AppModel()

    var body: some View {
        NavigationStack { HomePage(home: SampleHome.home()) }.tint(Theme.Ink.link)
            .sheet(isPresented: .constant(true)) { content().environmentObject(model) }
    }
}
#endif
