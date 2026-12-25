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
        center.setNotificationCategories([UNNotificationCategory(identifier: "SIGN_REQUEST", actions: [],
                                                                 intentIdentifiers: [], options: [])])
        center.getNotificationSettings { s in
            if s.authorizationStatus == .authorized {
                DispatchQueue.main.async { application.registerForRemoteNotifications() }
            }
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Store.apnsToken = deviceToken.hex
        Task { @MainActor in await AppModel.shared.syncTokens() }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in AppModel.shared.notice = "Push registration failed: \(error.localizedDescription)" }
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

    /// A tap on the banner opens the request in the app.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if case .request(let relay, let rid, _) = PushWire.open(response.notification.request.content.userInfo) {
            Task { @MainActor in AppModel.shared.open(rid: rid, rk: relay.rk) }
        }
        completionHandler()
    }
}
