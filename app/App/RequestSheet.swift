import AgentSignCore
import SwiftUI
import UIKit

/// The card of a request in a sheet. The sheet is as high as the card, up to the full height, so Deny
/// and Approve always show. Closing it answers nothing.
struct RequestSheet: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var controller: RequestController
    /// What a link on the notification card asked for.
    var page: Store.Page = .request
    /// The height of the whole sheet at its largest.
    var room: CGFloat = CardSheetPage<EmptyView>.largest

    @State private var key: HostKeyToTrust?
    @State private var openedPage = false

    var body: some View {
        CardSheetPage(room: room, close: { model.closeSheet() }) { space, fit in
            RequestCard(controller, space: space, note: model.showsCloseHint ? CardText.closingDoesNotDeny : nil,
                        open: { $0 == .trust ? openTrust() : model.help(controller) }, onHeight: fit)
        }
        .onChange(of: controller.card.trustLink != nil, initial: true) {
            // The checks must name the key first.
            guard page == .trust, !openedPage, controller.card.trustLink != nil else { return }
            openedPage = true
            openTrust()
        }
        .sheet(item: $key, onDismiss: { controller.isCovered = false }) { k in
            TrustSheet(key: k, requestEnded: controller.phase.isEnd) { try controller.trustHost(as: $0) }
        }
    }

    private func openTrust() {
        guard let review = controller.review, let k = HostKeyToTrust(review, pins: Store.hosts.names) else { return }
        controller.isCovered = true
        key = k
    }
}

/// `Close`, and a card under it, in a sheet that is as high as both.
struct CardSheetPage<Card: View>: View {
    @State private var height: CGFloat = 0
    @State private var detent: PresentationDetent = .medium
    var room: CGFloat = Self.largest
    /// From `Close` to the card. The real card brings its own margin, which is more than enough.
    var gap: CGFloat = -Theme.Space.s
    let close: () -> Void
    /// Gets the room for the card, and what to call with the height that the card wants.
    @ViewBuilder let card: (CGFloat, @escaping (CGFloat) -> Void) -> Card

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button("Close", action: close)
                .textRole(.row, color: Theme.Ink.link)
                .frame(minHeight: Theme.Size.hitArea)
                .padding(.top, Theme.Space.m)
                .padding(.horizontal, Theme.Size.cardPadding)
                .accessibilityIdentifier("sheet.close")
            card(room - bar, fit)
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, gap)
        }
        .presentationDetents(height > 0 ? [.height(height), .large] : [.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.cardPage)
    }

    private var bar: CGFloat { Theme.Size.hitArea + Theme.Space.m + gap }

    private func fit(_ card: CGFloat) {
        let new = ceil(card) + bar
        guard abs(new - height) > 1 else { return }
        height = new
        // A sheet that the owner dragged to full height stays there.
        if detent != .large { detent = .height(new) }
    }

    /// The screen without its safe areas and the gap over a sheet of full height.
    static var largest: CGFloat {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let w = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first else { return .infinity }
        return w.bounds.height - w.safeAreaInsets.top - w.safeAreaInsets.bottom - Theme.Space.m
    }
}
