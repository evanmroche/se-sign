import AgentSignCore
import SwiftUI
import UIKit
import UserNotifications
import UserNotificationsUI

/// The long-press view: the checked request, then Approve (Face ID, signs here) or Deny.
/// The notification has no actions, because the Face ID keys cannot sign in the background.
final class NotificationViewController: UIViewController, UNNotificationContentExtension {
    private var host: UIHostingController<AnyView>?
    private var model: ApprovalController?

    override func viewDidLoad() {
        super.viewDidLoad()
        RelayClient.appVersion = ReleaseVersion.app.text
        preferredContentSize = CGSize(width: view.bounds.width, height: 120)
    }

    func didReceive(_ notification: UNNotification) {
        let info = notification.request.content.userInfo
        let id = notification.request.identifier
        let opened = PushWire.open(info)
        guard case .request(let relay, let rid, _) = opened else {
            mount(AnyView(Text(opened == .unreadable ? "Unlock this iPhone. Then open Agent Sign." : "This request is not from a paired relay.").padding(16).foregroundStyle(.secondary)))
            return
        }
        let cached = (info["signed"] as? Data).flatMap { try? JSONDecoder().decode(SignedResponse.self, from: $0) }
        let m = ApprovalController(relay: relay, requestID: rid, cached: cached)
        m.onFinished = { [weak self] in
            self?.extensionContext?.dismissNotificationContentExtension()
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
        }
        model = m
        mount(AnyView(ApprovalCard(model: m) { [weak self] h in self?.setHeight(h) }))
        Task { await m.refresh() }
    }

    private func mount(_ v: AnyView) {
        host?.view.removeFromSuperview()
        host?.removeFromParent()
        let h = UIHostingController(rootView: v)
        h.view.backgroundColor = .clear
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

    /// The card reports its real height after each layout. The extension takes that height.
    private func setHeight(_ h: CGFloat) {
        guard h > 0, abs(preferredContentSize.height - ceil(h)) > 0.5 else { return }
        preferredContentSize = CGSize(width: view.bounds.width, height: ceil(h))
    }
}
