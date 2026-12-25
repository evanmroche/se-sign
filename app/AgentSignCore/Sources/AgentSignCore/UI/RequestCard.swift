#if os(iOS)
import SwiftUI
import UIKit

/// The card of a running request on the iPhone, in a notification and in a sheet of the app. The
/// host gives the room, and opens what the card itself cannot.
public struct RequestCard: View {
    @ObservedObject private var controller: RequestController
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scene
    private let space: CGFloat
    private let note: String?
    private let open: (Store.Page) -> Void
    private let onHeight: (CGFloat) -> Void

    /// `space`: the most height that the host can give.
    /// `note`: a gray line under the buttons, while the owner can still answer.
    /// `open`: a link that leaves the card: `trust` or `unexpected`.
    /// `onHeight`: the height that the card wants now.
    public init(_ controller: RequestController, space: CGFloat, note: String? = nil, open: @escaping (Store.Page) -> Void,
                onHeight: @escaping (CGFloat) -> Void) {
        self.controller = controller
        self.space = space
        self.note = note
        self.open = open
        self.onHeight = onHeight
    }

    public var body: some View {
        WantedHeight {
            ApprovalCardView(controller.card, space: space, note: controller.phase.isEnd ? nil : note, actions: actions)
            Color.clear.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
        }
        // Another request is another card, so its controls and its wait start new.
        .id(ObjectIdentifier(controller))
        .onAppear {
            controller.voiceOver = voiceOver
            controller.appeared()
        }
        .onDisappear { controller.disappeared() }
        .onChange(of: voiceOver) { controller.voiceOver = voiceOver }
        .onChange(of: scene) { if scene == .active { controller.cameBack() } }
    }

    private var actions: CardActions {
        CardActions(press: { controller.perform($0) }, pick: { controller.pick($0) }, set: { controller.set($0, $1) },
                    showDetails: { controller.showDetails($0) }, openSubject: { controller.openSubject() }, open: { controller.open($0) },
                    trust: { open(.trust) }, unexpected: { open(.unexpected) }, warningsSeen: { controller.warningsSeen($0) })
    }
}

/// Gives the first view the room that there is, and the second one the height that the first wants.
private struct WantedHeight: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: .init(bounds.size))
        let wanted = subviews[0].sizeThatFits(.init(width: bounds.width, height: nil)).height
        subviews[1].place(at: bounds.origin, proposal: .init(width: 0, height: wanted))
    }
}

/// The card in the notification: one request at a time.
public struct NotificationCard: View {
    @ObservedObject private var cards: NotificationCards
    @Environment(\.lessMotion) private var lessMotion
    private let space: CGFloat
    private let open: (Store.Page) -> Void
    private let onHeight: (CGFloat) -> Void

    public init(_ cards: NotificationCards, space: CGFloat, open: @escaping (Store.Page) -> Void, onHeight: @escaping (CGFloat) -> Void) {
        self.cards = cards
        self.space = space
        self.open = open
        self.onHeight = onHeight
    }

    public var body: some View {
        ZStack(alignment: .top) {
            if let c = cards.current {
                RequestCard(c, space: space, open: open, onHeight: onHeight)
                    .id(ObjectIdentifier(c))
                    .transition(lessMotion ? .opacity : .push(from: .trailing))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: cards.current.map(ObjectIdentifier.init))
        .background(Theme.cardPage)
    }
}

/// The card of a push that names no request of a paired relay, or that cannot be read yet.
public struct NoRequestCard: View {
    private let phase: RequestPhase
    private let openApp: () -> Void

    /// `isLocked`: the keys cannot be read before the first unlock.
    public init(isLocked: Bool, openApp: @escaping () -> Void) {
        phase = isLocked ? .deviceLocked : .notPaired
        self.openApp = openApp
    }

    public var body: some View {
        ApprovalCardView(CardModel(nil, relay: "", state: CardState(phase: phase, timeLeft: 0, now: Date()), words: .current),
                         actions: CardActions(press: { if $0 == .openApp { openApp() } }))
    }
}

extension RequestController {
    public convenience init(relay: Relay, requestID: String, cached: SignedResponse? = nil) {
        // The service extension passes the relay's answer on. Its signature is checked again here.
        let checked = cached.flatMap { $0.verify(with: relay) ? try? $0.request() : nil }
        self.init(relay: relay, requestID: requestID, cached: checked, services: .live(relay), words: .current,
                  showDetails: UserDefaults.appGroup.bool(forKey: Theme.showDetailsKey))
    }

    public convenience init(relay: Relay, request: SignRequest) {
        self.init(relay: relay, requestID: request.id, cached: request, services: .live(relay), words: .current,
                  showDetails: UserDefaults.appGroup.bool(forKey: Theme.showDetailsKey))
    }
}

extension UserDefaults {
    /// The App Group's defaults, shared by the app and its extensions. Standard if the group is unset.
    public static var appGroup: UserDefaults { UserDefaults(suiteName: Store.appGroup) ?? .standard }
}
#endif
