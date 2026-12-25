#if DEBUG && targetEnvironment(simulator)
import SwiftUI

private typealias R = SampleRequest

/// The texts of the banners, from the code that writes the real ones. iOS draws a real banner, so the
/// shape here is only near to it.
final class BannerSamples: SampleSet {
    override var samples: [Sample] {
        let relay = R.relay.name
        func request(_ id: String, _ v: Review, ended: RequestPhase? = nil) -> Sample { banner(id, [CardText.banner(v, ended: ended)], relay: relay) }
        func banner(_ id: String, _ all: [CardText.Banner], relay: String? = nil) -> Sample {
            Sample(id, ends: [String(all.last!.body.split(separator: " ").last!)]) { BannerPicture(all: all, relay: relay) }
        }
        return [
            request("banner.login", R.login()),
            request("banner.commit", R.commit()),
            request("banner.tag", R.git(R.tagText("v1.4.0", "Pod timer fix."))),
            request("banner.access", R.access()),
            request("banner.unknown", R.login(nil, user: "root")),
            request("banner.differentkey", R.review(R.loginRequest(user: "root"), pins: [R.fingerprint(8): "web-01"])),
            request("banner.forwarded", R.login(forwarded: true)),
            request("banner.release", R.commit("Agent Sign release: 1.4.0")),
            banner("banner.refused", [CardText.banner(R.login { $0.binds = [] }), CardText.banner(R.commit { $0.payload = Data("x".utf8).base64EncodedString() })], relay: relay),
            banner("banner.ended", [CardText.banner(R.commit(), ended: .elsewhere(.approve, on: "mac-desk")), CardText.banner(R.login(), ended: .expired)], relay: relay),
            banner("banner.nofetch", [.noFetch(relay: relay)], relay: relay),
            banner("banner.timeout", [.timeout(relay: relay)], relay: relay),
            banner("banner.unpaired", [.unpaired]),
            banner("banner.empty", [.empty]),
            banner("banner.raw", [.raw]),
            banner("banner.unknown.push", [.unpaired]),
            banner("demo.banner", [.init(DemoBanner.title, DemoBanner.body)]),
            banner("banner.hidden", [.init("Agent Sign", CardText.Banner.hidden)]),
        ]
    }
}

private struct BannerPicture: View {
    @Environment(\.dynamicTypeSize) private var size
    let all: [CardText.Banner]
    let relay: String?

    var body: some View {
        VStack(spacing: Theme.Space.s) {
            ForEach(all, id: \.title) { b in
                HStack(alignment: .top, spacing: Theme.Space.m) {
                    if !size.isAccessibilitySize { AgentSignTile(size: 38) }
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(verbatim: b.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                            Spacer(minLength: Theme.Space.s)
                            if !size.isAccessibilitySize { Text("now").font(.footnote).foregroundStyle(Theme.Ink.secondary) }
                        }
                        let subtitle = Banners.subtitle(b, relay: relay)
                        if !subtitle.isEmpty { Text(verbatim: subtitle).font(.subheadline.weight(.medium)) }
                        Text(verbatim: b.body).font(.subheadline).lineLimit(4)
                    }
                    .foregroundStyle(Theme.Ink.primary)
                }
                .padding(Theme.Space.m)
                .background(Theme.cardSurface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            }
            Spacer()
        }
        .padding(.horizontal, Theme.Space.s)
        .padding(.top, Theme.Size.hitArea)
        .frame(maxWidth: .infinity)
        .background(Theme.Fill.neutral)
    }
}
#endif
