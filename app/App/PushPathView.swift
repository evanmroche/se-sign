import AgentSignCore
import SwiftUI

/// Asks once after a pairing if the relay may send banners, and shows who handles one on its way. Until a
/// yes, the relay has no push address.
struct PushPathPage: View {
    let relay: String
    let offer: BannerOffer
    let answer: (Bool) -> Void

    var body: some View {
        let words = PhoneText.bannerOffer(offer, relay: relay)
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            NameText(words.fact).textRole(.act).accessibilityAddTraits(.isHeader)
            // An older relay does not seal its pushes, so the picture would be wrong.
            if offer == .direct { BannerWay(relay: relay) }
            if let s = words.sentence { NameText(s).textRole(.value, color: Theme.Ink.secondary) }
            VStack(spacing: Theme.Space.s) {
                if offer == .notPossible {
                    SheetButton("Done") { answer(false) }
                } else {
                    SheetButton("Turn on banners") { answer(true) }
                    SheetButton("Not now", .neutral) { answer(false) }
                }
            }
        }
    }
}

/// Every relay and its banners: why the app must stay open.
struct BannersPage: View {
    let home: HomeSnapshot

    var body: some View {
        List {
            Section {
                ForEach(home.relays) { r in
                    let page = RelayPageModel(r, in: home)
                    NavigationLink(value: Route.relay(r.id)) {
                        ListRow(lead: .mark(page.banners.tone), title: page.name, second: Self.text(page.banners))
                    }
                }
            } header: {
                ListHeader("Banners")
            } footer: {
                if let why = home.relays.first.map({ RelayPageModel($0, in: home) })?.bannerFooter, home.relays.count == 1 { Text(verbatim: why) }
                else { Text("Open a relay to turn its banners on or off.") }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Relays")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The title of a line in trouble says what is wrong. The others are only "Banners".
    private static func text(_ l: StateLine) -> String { l.title == "Banners" ? l.text ?? "" : l.title }
}
