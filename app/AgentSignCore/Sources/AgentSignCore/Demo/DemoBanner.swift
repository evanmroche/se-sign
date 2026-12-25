#if canImport(UserNotifications)
import Foundation
import UserNotifications

/// The sample banner of the demo. This device makes it for itself.
public enum DemoBanner {
    public static let category = "DEMO_REQUEST"
    static let id = "demo"
    /// Time to lock the iPhone.
    public static let delay: TimeInterval = 5

    public static let title = "Demo: \(DemoExample.login.title)"
    public static let body = "Touch and hold to see it. Nothing is signed."
    /// In place of the body, when iOS hides the previews.
    public static let hidden = "Demo"

    static func request() -> UNNotificationRequest {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.categoryIdentifier = category
        return UNNotificationRequest(identifier: id, content: c, trigger: UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false))
    }

    /// True only for the banner that this device made. A push can name the category too, but it has another trigger.
    public static func isOwn(_ r: UNNotificationRequest) -> Bool {
        r.content.categoryIdentifier == category && r.trigger is UNTimeIntervalNotificationTrigger
    }

    public static func show() { UNUserNotificationCenter.current().add(request()) }

    /// Takes it away, also before it came.
    public static func remove() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }
}
#endif
