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
    var room: CGFloat = Self.largest

    @State private var height: CGFloat = 0
    @State private var detent: PresentationDetent = .medium
    @State private var key: HostKeyToTrust?
    @State private var openedPage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button("Close") { model.closeSheet() }
                .textRole(.row, color: Theme.Ink.link)
                .frame(minHeight: Theme.Size.hitArea)
                .padding(.top, Theme.Space.m)
                .padding(.horizontal, Theme.Size.cardPadding)
                .accessibilityIdentifier("sheet.close")
            RequestCard(controller, space: room - Self.bar, note: model.showsCloseHint ? CardText.closingDoesNotDeny : nil,
                        open: { $0 == .trust ? openTrust() : model.help(controller) }, onHeight: fit)
                .frame(maxHeight: .infinity, alignment: .top)
                // The card brings its own margin.
                .padding(.top, -Theme.Space.s)
        }
        .presentationDetents(height > 0 ? [.height(height), .large] : [.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.cardPage)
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

    private static let bar = Theme.Size.hitArea + Theme.Space.m - Theme.Space.s

    private func openTrust() {
        guard let review = controller.review, let k = HostKeyToTrust(review, pins: Store.hosts.names) else { return }
        controller.isCovered = true
        key = k
    }

    private func fit(_ card: CGFloat) {
        let new = ceil(card) + Self.bar
        guard abs(new - height) > 1 else { return }
        height = new
        // A sheet that the owner dragged to full height stays there.
        if detent != .large { detent = .height(new) }
    }

    /// The screen without its safe areas and the gap over a sheet of full height.
    private static var largest: CGFloat {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        guard let w = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first else { return .infinity }
        return w.bounds.height - w.safeAreaInsets.top - w.safeAreaInsets.bottom - Theme.Space.m
    }
}
