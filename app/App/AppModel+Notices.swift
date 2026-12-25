import AgentSignCore
import UIKit
import UserNotifications

extension AppModel {
    /// Reads the settings of iOS. The owner can change them while the app is away.
    func checkNotices() async {
        let s = await UNUserNotificationCenter.current().notificationSettings()
        let permission: NoticeSettings.Permission
        switch s.authorizationStatus {
        case .notDetermined: permission = .notAsked
        case .denied: permission = .denied
        default: permission = .allowed
        }
        let now = NoticeSettings(permission, banners: s.alertSetting != .disabled, timeSensitive: s.timeSensitiveSetting != .disabled)
        if now != notices { notices = now }
        // The demo sends nothing, so this waits for its end.
        if permission == .allowed, !showsDemo { UIApplication.shared.registerForRemoteNotifications() }
    }

    /// iOS asks only once. After a no, only its settings can turn notifications on.
    func allowNotices() async {
        await checkNotices()
        switch notices?.permission {
        case .denied?: perform(.openSettings)
        case .notAsked?:
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            await checkNotices()
        default: break
        }
    }

    func gotToken(_ token: Data) {
        Store.apnsToken = token.hex
        Task { await engine.syncPush() }
    }

    /// iOS tries again at each return to the app, so the same reason shows once.
    func noToken(_ why: String) {
        guard why != lastPushProblem else { return }
        lastPushProblem = why
        say(CardText.Keys.pushDidNotStart, detail: why)
    }

    /// Asks Apple for the channel of this build when it is not known. Nothing waits for this: the push
    /// address and the pairing must work without the answer.
    func askChannel() {
        guard !asksChannel, !engine.relays.isEmpty, UIApplication.shared.applicationState == .active else { return }
        asksChannel = true
        Task {
            let new = await AppBuild.askChannel()
            asksChannel = false
            if new { await engine.syncPush() }
        }
    }
}
