import AgentSignCore
import SwiftUI
import UIKit
import UserNotifications
import UserNotificationsUI

/// The long-press view: the checked request, then Approve (Face ID, signs here) or Deny.
/// The notification has no actions, because the Face ID keys cannot sign in the background.
final class NotificationViewController: UIViewController, UNNotificationContentExtension {
    private var host: UIHostingController<AnyView>?
    private lazy var cards = NotificationCards(
        make: { [weak self] i in
            let c = RequestController(relay: i.relay, requestID: i.rid, cached: i.cached)
            c.onAction = { if $0 == .openApp { self?.openApp() } }
            return c
        },
        removeBanner: { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [$0]) },
        close: { [weak self] in self?.extensionContext?.dismissNotificationContentExtension() })

    override func viewDidLoad() {
        super.viewDidLoad()
        RelayClient.appVersion = ReleaseVersion.app.text
    }

    /// iOS calls this again for a new push while the card is open.
    func didReceive(_ notification: UNNotification) {
        let info = notification.request.content.userInfo
        switch PushWire.open(info) {
        case .request(let relay, let rid, let exp):
            let cached = (info["signed"] as? Data).flatMap { try? JSONDecoder().decode(SignedResponse.self, from: $0) }
            let isFirst = cards.current == nil
            cards.add(.init(notification: notification.request.identifier, relay: relay, rid: rid, exp: exp, cached: cached))
            if isFirst {
                mount(NotificationCard(cards, space: space, open: { [weak self] in self?.openApp($0) },
                                       onHeight: { [weak self] in self?.setHeight($0) }))
            }
        case let other:
            // It must not take the place of a request.
            guard cards.current == nil else { return }
            let card = NoRequestCard(isLocked: other == .unreadable) { [weak self] in self?.openApp() }
            mount(card.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] in self?.setHeight($0) }
                .fixedSize(horizontal: false, vertical: true))
        }
    }

    /// iOS does not tell the app which link was used, so the card writes it down first.
    private func openApp(_ page: Store.Page = .request) {
        if let c = cards.current { Store.setTarget(page, rid: c.requestID, rk: c.relay.rk) }
        extensionContext?.performNotificationDefaultAction()
    }

    /// The most height that iOS gives the card. Past it, iOS cuts the buttons off.
    private var space: CGFloat {
        let screen = view.window?.windowScene?.screen ?? UIScreen.main
        return screen.bounds.height - Self.around
    }

    /// The header of the notification, and the room above and under it.
    private static let around: CGFloat = 200

    private func mount(_ v: some View) {
        host?.view.removeFromSuperview()
        host?.removeFromParent()
        let h = UIHostingController(rootView: AnyView(v.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)))
        h.view.backgroundColor = UIColor(Theme.cardPage)
        h.safeAreaRegions = []
        addChild(h)
        h.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(h.view)
        NSLayoutConstraint.activate([
            h.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            h.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            h.view.topAnchor.constraint(equalTo: view.topAnchor),
            h.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        h.didMove(toParent: self)
        host = h
    }

    /// The card says how high it wants to be. The extension takes that height.
    private func setHeight(_ h: CGFloat) {
        guard h > 0, abs(preferredContentSize.height - ceil(h)) > 0.5 else { return }
        preferredContentSize = CGSize(width: view.bounds.width, height: ceil(h))
    }
}
