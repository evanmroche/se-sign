import AgentSignCore
import UserNotifications

/// Runs when a push arrives. It fetches the request from the paired relay, checks it, and writes
/// the banner. The push itself holds only the request ID, sealed (design: "Push").
final class NotificationService: UNNotificationServiceExtension {
    private var handler: ((UNNotificationContent) -> Void)?
    private var content: UNMutableNotificationContent?
    /// Set while the relay is asked.
    private var relay: String?
    /// The fetch and the time limit end on different threads. The first one answers.
    private let lock = NSLock()

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        RelayClient.appVersion = ReleaseVersion.app.text
        // A new push is a good moment to drop banners whose requests have expired.
        Banners.sweepExpired()
        guard let c = request.content.mutableCopy() as? UNMutableNotificationContent else {
            contentHandler(request.content)
            return
        }
        c.categoryIdentifier = Banners.category
        c.threadIdentifier = "agent-sign"
        let info = request.content.userInfo
        let opened = PushWire.open(info)
        if case .request(let r, let id, let exp) = opened { c.userInfo = PushWire.banner(info, relay: r, rid: id, exp: exp) }
        lock.withLock { (handler, content) = (contentHandler, c) }
        switch PushStep(opened, sealed: info["b"] != nil) {
        case .keep: finish { _ in }
        case .show(let b, let card): finish { Banners.write(b, card: card, into: $0) }
        case .fetch(let r, let rid):
            lock.withLock { relay = r.name }
            Task { [weak self] in
                let f = await Banners.fetch(rid, from: RelayClient(relay: r))
                self?.finish {
                    // A request that has ended has no card.
                    Banners.write(f.banner, relay: r.name, card: !f.banner.quiet, into: $0)
                    if let s = f.signed { $0.userInfo["signed"] = try? JSONEncoder().encode(s) }
                }
            }
        }
    }

    /// Only the first call gets the content, so nothing changes it after iOS has it.
    private func finish(_ write: (UNMutableNotificationContent) -> Void) {
        let (c, h) = lock.withLock {
            defer { (content, handler) = (nil, nil) }
            return (content, handler)
        }
        guard let c, let h else { return }
        write(c)
        h(c)
    }

    /// iOS is about to stop the extension. Show what we have.
    override func serviceExtensionTimeWillExpire() {
        guard let relay = lock.withLock({ relay }) else { return finish { _ in } }
        finish { Banners.write(.timeout(relay: relay), relay: relay, into: $0) }
    }
}
