#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import SwiftUI

/// A card with its own state, so the controls work in the gallery. It signs and sends nothing.
struct SampleCard: View {
    /// The width that a notification gives the card on a common iPhone.
    static let phoneWidth: CGFloat = 361

    @State private var state: CardState
    private let review: Review?
    private let relay: String
    private let words: DeviceWords
    private let width: CGFloat
    private let space: CGFloat?

    /// `space`: the most height of the card. Nil: the screen, or on the Mac a small display.
    init(_ review: Review?, _ phase: RequestPhase = .ready, left: Int = 48, relay: String = SampleRequest.relay.name, width: CGFloat = phoneWidth,
         space: CGFloat? = nil, change: (inout CardState) -> Void = { _ in }) {
        #if os(macOS)
        words = .mac
        #else
        words = .iPhone
        #endif
        var s = CardState(phase: phase, timeLeft: left, now: Sample.now)
        s.locale = Locale(identifier: "en_GB")
        s.timeZone = .gmt
        change(&s)
        _state = State(initialValue: s)
        self.review = review
        self.relay = relay
        self.width = width
        self.space = space
    }

    private var model: CardModel {
        CardModel(review, relay: relay, state: state, words: words)
    }

    /// The same card with details on.
    func withDetails() -> SampleCard {
        var card = self, s = state
        s.choices.showDetails = true
        card._state = State(initialValue: s)
        return card
    }

    private var actions: CardActions {
        CardActions(press: { _ in }, pick: { state.choices.pick($0) }, set: { state.choices.set($0, $1) }, showDetails: { state.choices.showDetails = $0 },
                    openSubject: { state.choices.subjectOpened = true }, open: { state.choices.opened.insert($0) },
                    warningsSeen: { state.choices.warningsSeen = $0 })
    }

    var body: some View {
        #if os(macOS)
        // 1280 x 800, without the menu bar, the Dock and a margin.
        ApprovalCardView(model, isSmall: state.phase.usesSmallPanel, space: space ?? 670, actions: actions)
        #else
        GeometryReader { g in
            ApprovalCardView(model, space: space ?? g.size.height, actions: actions)
                .frame(width: width)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.Fill.neutral)
        #endif
    }
}

extension Sample {
    /// A card on the panel of the Mac, and as in a notification on the iPhone.
    static func card(_ id: String, details: Bool = false, ends: [String] = [], _ card: @escaping @MainActor () -> SampleCard) -> Sample {
        Sample(id, .panel, ends: ends) { details ? card().withDetails() : card() }
    }
}
#endif
