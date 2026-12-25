#if canImport(SwiftUI)
import SwiftUI

/// What only a card of the demo has: the band, the word Demo in place of the relay, and its own buttons. Only
/// `DemoCard` makes one, so no text of a relay can set it or take it away.
struct DemoLook {
    /// After Deny.
    var buttons: [AnyView]
}

/// The card of the demo, in the app and in a notification. It takes a `DemoController` and nothing else.
public struct DemoCard: View {
    @ObservedObject private var run: DemoRun
    private let space: CGFloat
    private let end: () -> Void
    private let onHeight: (CGFloat) -> Void

    /// `space`: the most height that the host can give. `end`: closes the demo. `onHeight`: the height that the
    /// card wants now.
    public init(_ run: DemoRun, space: CGFloat, end: @escaping () -> Void, onHeight: @escaping (CGFloat) -> Void) {
        self.run = run
        self.space = space
        self.end = end
        self.onHeight = onHeight
    }

    public var body: some View {
        OneCard(demo: run.card, space: space, end: end, next: { run.next() }, onHeight: onHeight).id(ObjectIdentifier(run.card))
    }

    private struct OneCard: View {
        @ObservedObject var demo: DemoController
        let space: CGFloat
        let end, next: () -> Void
        let onHeight: (CGFloat) -> Void

        var body: some View {
            WantedHeight {
                ApprovalCardView(demo.card, look: DemoLook(buttons: buttons), space: space, actions: actions)
                Color.clear.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
            }
            .onAppear { demo.appeared() }
            .onDisappear { demo.stop() }
        }

        private var actions: CardActions {
            CardActions(press: { if $0 == .deny { demo.deny() } }, pick: { demo.pick($0) }, set: { demo.set($0, $1) },
                        showDetails: { demo.showDetails($0) }, openSubject: { demo.openSubject() }, open: { demo.open($0) },
                        warningsSeen: { demo.warningsSeen($0) })
        }

        private var buttons: [AnyView] {
            if case .over = demo.phase {
                return [AnyView(SheetButton("End demo", .neutral, action: end).accessibilityIdentifier("demo.end")),
                        AnyView(SheetButton("Next example", action: next).accessibilityIdentifier("demo.next"))]
            }
            return demo.tryIsReady.map { [AnyView(TryButton(isReady: $0) { demo.tryApprove() })] } ?? []
        }
    }
}

/// The button of the demo in the place of Approve. An outline with no symbol, and never blue.
private struct TryButton: View {
    let isReady: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: "Try Approve").textRole(.button).multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Space.m)
                .padding(.vertical, Theme.Space.s)
                .frame(maxWidth: .infinity, minHeight: Theme.Size.button)
                .overlay { RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous).strokeBorder(Theme.controlBorder, lineWidth: 1.5) }
        }
        .buttonStyle(PressStyle())
        .disabled(!isReady)
        .opacity(isReady ? 1 : Theme.Opacity.notReady)
        .accessibilityIdentifier("demo.try")
    }
}
#endif
