import AgentSignCore
import UserNotifications

/// Runs when a push arrives. It fetches the request from the paired relay, checks it, and writes
/// the banner. The push itself holds only the request ID, sealed (design: "Push").
final class NotificationService: UNNotificationServiceExtension {
    private var handler: ((UNNotificationContent) -> Void)?
    private var content: UNMutableNotificationContent?

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        handler = contentHandler
        RelayClient.appVersion = ReleaseVersion.app.text
        // A new push is a good moment to drop banners whose requests have expired.
        Banners.sweepExpired()
        guard let c = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        content = c
        c.categoryIdentifier = "SIGN_REQUEST"
        c.threadIdentifier = "agent-sign"
        let info = request.content.userInfo
        let relay: Relay, rid: String
        switch PushWire.open(info) {
        case .request(let r, let id, let exp):
            (relay, rid) = (r, id)
            // For the card, the tap, and `Banners`.
            c.userInfo["rid"] = id
            c.userInfo["rk"] = r.rk
            c.userInfo["exp"] = exp
            if info["b"] != nil, let exp, TimeInterval(exp) <= Date().timeIntervalSince1970 {
                quiet("This request has ended.")
                return
            }
        case .ended:
            quiet("This request has ended.")
            return
        case .unknown:
            // Only paired relays can put text on the screen.
            quiet("Not from a paired relay. Ignored.")
            return
        case .unreadable:
            done(title: c.title, body: c.body) // the fixed text of the push
            return
        case .empty:
            done(title: "Agent Sign", body: "A push with no request in it.")
            return
        }
        c.subtitle = relay.name
        Task {
            do {
                let signed = try await RelayClient(relay: relay).fetch(rid)
                let r = try signed.request()
                let review = Checks.review(r, relay: relay, context: Store.checkContext())
                c.userInfo["signed"] = try JSONEncoder().encode(signed)
                done(title: review.bannerTitle, body: review.bannerBody)
            } catch {
                done(title: "Request from \(relay.name)", body: "Cannot fetch it: \(error). Open Agent Sign to retry.")
            }
        }
    }

    /// No sound and no card.
    private func quiet(_ body: String) {
        content?.sound = nil
        content?.interruptionLevel = .passive
        content?.categoryIdentifier = ""
        done(title: "Agent Sign", body: body)
    }

    private func done(title: String, body: String) {
        guard let c = content, let h = handler else { return }
        c.title = title
        c.body = body
        handler = nil
        h(c)
    }

    /// iOS is about to kill the extension. Show what we have.
    override func serviceExtensionTimeWillExpire() {
        done(title: "Agent Sign request", body: "Press and hold to review.")
    }
}
