#if canImport(UserNotifications)
import Foundation
import UserNotifications

/// Removes Agent Sign banners that no longer need an answer (design: "Push"). A banner carries the
/// request id (`rid`), the relay (`rk`), and when the request expires (`exp`).
public enum Banners {
    /// Removes the banner of one request: it was answered on another device, or it ended.
    public static func remove(rid: String, rk: String?, done: (() -> Void)? = nil) {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { list in
            let ids = list.filter { n in
                let info = n.request.content.userInfo
                return info["rid"] as? String == rid && (rk == nil || info["rk"] as? String == rk)
            }.map(\.request.identifier)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
            done?()
        }
    }

    /// Removes every banner whose request has expired.
    public static func sweepExpired(now: Date = Date(), done: (() -> Void)? = nil) {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { list in
            let ids = list.filter { n in
                guard let exp = (n.request.content.userInfo["exp"] as? NSNumber)?.doubleValue else { return false }
                return exp <= now.timeIntervalSince1970
            }.map(\.request.identifier)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
            done?()
        }
    }
}
#endif
