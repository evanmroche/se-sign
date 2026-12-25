#if DEBUG && targetEnvironment(simulator)
import AgentSignCore
import SwiftUI

/// The demo. The word DEMO of the band must be on every picture of it, so the check looks for it.
final class DemoSamples: SampleSet {
    /// The room on a screen of 375 x 667.
    private static let small: CGFloat = 635

    override var samples: [Sample] {
        func page(_ id: String, _ banner: DemoPage.Banner, _ end: String) -> Sample { Sample(id, ends: ["DEMO", end]) { DemoPage(banner: banner).tint(Theme.Ink.link) } }
        func card(_ id: String, _ e: DemoExample, _ phase: DemoController.Phase = .open, left: Int = 48, size: DynamicTypeSize? = nil, last end: String) -> Sample {
            Sample(id, ends: ["DEMO", end]) {
                DemoPage(banner: .ready).tint(Theme.Ink.link)
                    .sheet(isPresented: .constant(true)) {
                        DemoSheet(run: .sample(e, phase, left: left), room: size == nil ? CardSheetPage<EmptyView>.largest : Self.small)
                            .modifier(FixedSize(size: size))
                    }
            }
        }
        return [
            page("demo.list", .ready, "Show me a banner"),
            page("demo.banner.wait", .waiting, "5 seconds"),
            page("demo.banner.off", .off, "Turn on in Settings"),
            card("demo.card", .login, last: "Try Approve"),
            card("demo.card.unknown", .unknownHost, left: 46, last: "Try Approve"),
            card("demo.card.access", .access, left: 51, last: "Try Approve"),
            card("demo.card.refused", .refused, left: 55, last: "Deny"),
            card("demo.faceid", .login, .asking, last: "Nothing is signed"),
            card("demo.ended", .login, .over(.ended), last: "Next example"),
            card("demo.denied", .login, .over(.denied), last: "Next example"),
            card("demo.expired", .login, .over(.expired), left: 0, last: "Next example"),
            card("demo.card.ax3", .login, size: .accessibility3, last: "Try Approve"),
            card("demo.ended.ax3", .login, .over(.ended), size: .accessibility3, last: "Next example"),
            Sample("demo.banner.card", ends: ["DEMO", "Try Approve"]) {
                DemoCard(.sample(.login, left: 55), space: .infinity, end: {}, onHeight: { _ in })
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                    .padding(.horizontal, Theme.Space.l)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.Fill.neutral)
            },
            Sample("demo.stopped", ends: ["real request came"]) {
                NavigationStack { HomePage(home: SampleHome.home { $0.waiting = [SampleHome.requests[1]] }, note: DemoView.stopped) }
            },
        ]
    }
}

private struct FixedSize: ViewModifier {
    let size: DynamicTypeSize?
    func body(content: Content) -> some View {
        if let size { content.dynamicTypeSize(size) } else { content }
    }
}
#endif
