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
            RootView()
                .modifier(RunsInFront())
                .environmentObject(model)
                .onOpenURL { model.openLink($0) }
                #if DEBUG && targetEnvironment(simulator)
                .modifier(GalleryHook())
                #endif
        }
    }
}

/// The setup or the home screen, the pages over it, and the one sheet or notice that is open.
struct RootView: View {
    @EnvironmentObject var model: AppModel

    /// iOS drops a sheet that opens beside another one, so a sheet and a notice share one place.
    @MainActor private enum Shown: @preconcurrency Identifiable {
        case sheet(AppSheet), notice(AppNotice)

        var id: String { if case .sheet(let s) = self { return s.id } else { return "notice" } }
    }

    var body: some View {
        Group {
            if model.showsDemo { DemoView() } else { pages }
        }
        .sheet(item: Binding(get: { shown }, set: { if $0 == nil { close() } }), onDismiss: { model.screens.closed() }) { s in
            switch s {
            case .sheet(let s): page(s)
            case .notice(let n): page(n)
            }
        }
        // After the sheet, so that it holds there too.
        .tint(Theme.Ink.link)
    }

    private var pages: some View {
        let home = model.home()
        return NavigationStack(path: $model.path) {
            Group {
                if let setup = home.setup { SetupView(home: home, setup: setup) } else { HomeView() }
            }
            .navigationDestination(for: Route.self) { RoutePage(route: $0) }
        }
        .onChange(of: model.engine.waiting.open.first?.id) { model.openWhileConnecting() }
    }

    private func page(_ n: AppNotice) -> some View {
        FitSheet(n.title) {
            NoticePage(words: n.words, detail: n.detail, button: n.button?.title, run: {
                close()
                if let b = n.button { model.perform(b.action) }
            }, close: close)
        }
    }

    private var shown: Shown? { model.screens.sheet.map { .sheet($0) } ?? model.screens.notice.map { .notice($0) } }

    private func close() {
        if model.screens.sheet != nil { model.closeSheet() } else { model.screens.closeNotice() }
    }

    @ViewBuilder private func page(_ s: AppSheet) -> some View {
        switch s {
        case .card(let c, let page): RequestSheet(controller: c, page: page)
        case .demo(let run): DemoSheet(run: run, end: { model.endDemo() }, close: close)
        case .scan: ScanView()
        case .paste:
            FitSheet("Pairing link") {
                PasteForm(use: { link in
                    close()
                    model.screens.show(.pair(link), first: true)
                }, cancel: close)
            }
        case .pair(let link): PairView(link: link)
        case .banners(let relay, let offer):
            FitSheet {
                PushPathPage(relay: relay.name, offer: offer) { on in
                    close()
                    Task { await model.setBanners(on, rk: relay.rk) }
                }
            }
        case .paired(let relay):
            FitSheet {
                PairedPage(relay: relay.name, isConnected: model.home().relays.first { $0.id == relay.rk }?.hasAsked == true, connect: {
                    close()
                    model.path = [.serverPage(.agent)]
                }, done: close)
            }
        case .newKey: NewKeySheet()
        case .deleteKey(let k): DeleteKeySheet(key: k)
        case .replaceKeys(let only): ReplaceKeysSheet(only: only)
        case .renameHost(let name): RenameHostSheet(name: name)
        case .removeHost(let name): RemoveHostSheet(name: name)
        case .trust(let key): TrustSheet(key: key, requestEnded: false, trust: { try model.trust(key, as: $0) }, close: close)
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
        center.setNotificationCategories(Set([(Banners.category, CardText.Banner.hidden), (DemoBanner.category, DemoBanner.hidden)].map {
            UNNotificationCategory(identifier: $0, actions: [], intentIdentifiers: [], hiddenPreviewsBodyPlaceholder: $1, options: [])
        }))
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
        if DemoBanner.isOwn(response.notification.request) {
            Task { @MainActor in AppModel.shared.startDemo() }
            return completionHandler()
        }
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
