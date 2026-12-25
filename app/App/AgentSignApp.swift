import AgentSignCore
import SwiftUI
import UIKit
import UserNotifications

@main
struct AgentSignApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var model = AppModel.shared

    var body: some Scene {
        WindowGroup {
            HomeView()
                .modifier(RunsInFront())
                .environmentObject(model)
                .onOpenURL { model.openLink($0) }
                #if DEBUG && targetEnvironment(simulator)
                .modifier(GalleryHook())
                #endif
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        RelayClient.appVersion = ReleaseVersion.app.text
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        // No actions: Approve and Deny live in the long-press card, which can use Face ID. A
        // notification action runs in the background, where the Secure Enclave refuses Face ID.
        center.setNotificationCategories([UNNotificationCategory(identifier: Banners.category, actions: [], intentIdentifiers: [],
                                                                 hiddenPreviewsBodyPlaceholder: CardText.Banner.hidden, options: [])])
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in AppModel.shared.gotToken(deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in AppModel.shared.noToken(error.localizedDescription) }
    }

    /// A background push: remove the banner of a request that ended (answered on another device,
    /// denied, or expired). iOS may delay or drop these, so the app and the service extension
    /// also sweep expired banners whenever they run.
    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        guard case .ended(let relay, let rid) = PushWire.open(userInfo) else {
            completionHandler(.noData)
            return
        }
        Banners.remove(rid: rid, rk: relay.rk) {
            // The notification center answers on a thread of its own, and UIKit wants the main thread.
            Banners.sweepExpired { DispatchQueue.main.async { completionHandler(.newData) } }
        }
    }

    /// Show the banner even when the app is in front.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    /// A tap on the banner, or a link on the notification card.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        switch PushWire.open(response.notification.request.content.userInfo) {
        case .request(let relay, let rid, _):
            // The card wrote down which link it was. No record: the request.
            let page = Store.takeTarget(rid: rid, rk: relay.rk) ?? .request
            Task { @MainActor in AppModel.shared.open(rid: rid, rk: relay.rk, page: page) }
        case .unknown: Task { @MainActor in AppModel.shared.sayNotPaired() }
        case .ended, .unreadable, .empty: break
        }
        completionHandler()
    }
}
