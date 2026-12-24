#if canImport(UserNotifications)
import Foundation
import UserNotifications

/// Removes Agent Sign banners that no longer need an answer (design: "Push"). The service
/// extension does not always run, so a delivered push can still be sealed.
public enum Banners {
    /// Removes the banner of one request: it was answered on another device, or it ended.
    public static func remove(rid: String, rk: String, done: (() -> Void)? = nil) {
        remove(where: { $0.rid == rid && $0.rk == rk }, done: done)
    }

    /// Removes every banner whose request has expired.
    public static func sweepExpired(now: Date = Date(), done: (() -> Void)? = nil) {
        remove(where: { $0.exp.map { TimeInterval($0) <= now.timeIntervalSince1970 } ?? false }, done: done)
    }

    private static func remove(where match: @escaping (PushWire.Fields) -> Bool, done: (() -> Void)?) {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { list in
            let keys = (try? NotifyKeys.all()) ?? [:]
            let ids = list.filter { PushWire.fields($0.request.content.userInfo, keys: keys).map(match) ?? false }.map(\.request.identifier)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
            done?()
        }
    }
}
#endif
