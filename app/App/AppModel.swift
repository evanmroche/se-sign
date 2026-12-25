import AgentSignCore
import Combine
import SwiftUI
import UIKit

/// What opens over the home screen, one at a time.
@MainActor
enum AppSheet: @preconcurrency Identifiable {
    /// `page`: what a link on the notification card asked for.
    case card(RequestController, page: Store.Page)
    /// A card of the demo.
    case demo(DemoRun)
    /// The camera, for the code of a relay.
    case scan
    /// The same with a pasted link.
    case paste
    case pair(PairingLink)
    /// The question after a pairing: may this relay send banners?
    case banners(Relay, BannerOffer)
    /// The end of a pairing after the setup.
    case paired(Relay)
    case newKey
    case deleteKey(PhoneKey)
    /// Nil: every key. Else the keys that failed the last time.
    case replaceKeys([PhoneKey]?)
    /// The trusted keys with this name.
    case renameHost(String), removeHost(String)
    /// From the history: the request is over.
    case trust(HostKeyToTrust)

    var id: String {
        switch self {
        case .card(let c, _): return Self.card(rk: c.relay.rk, c.requestID)
        case .demo: return Self.demo
        case .scan: return "scan"
        case .paste: return "paste"
        case .pair(let l): return "pair \(l.code)"
        case .banners(let r, _): return "banners \(r.rk)"
        case .paired(let r): return "paired \(r.rk)"
        case .newKey: return "newKey"
        case .deleteKey(let k): return "deleteKey \(k.raw)"
        case .replaceKeys: return "replaceKeys"
        case .renameHost(let n): return "renameHost \(n)"
        case .removeHost(let n): return "removeHost \(n)"
        case .trust(let k): return "trust \(k.id)"
        }
    }

    static let demo = "demo"
    static func card(rk: String, _ rid: String) -> String { "card \(rk) \(rid)" }
}

/// The result of something the owner did, and at most one next step.
struct AppNotice {
    var words: Words
    /// The raw text of iOS, for the owner who wants it.
    var detail: String?
    var button: HomeStatus.Button?
    /// For the bar: what the owner did.
    var title: String?
}

/// The state of the app. The relays are in `engine`, the keys in `keys`, and what opens over the home
/// screen in `screens`. A view reads `home(at:)` and calls the actions.
@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()
    static let bundleID = Bundle.main.bundleIdentifier ?? ""

    let engine = PhoneEngine(.init(app: { AppBuild.current }, topic: bundleID, deviceName: UIDevice.current.name))
    let keyChanger = KeyChanger()

    @Published var keys = PhoneKeys()
    @Published var keyReading = HomeSnapshot.KeyReading.notYet
    let words = DeviceWords.current
    /// Nil: iOS did not say yet.
    @Published var notices: NoticeSettings?
    @Published var screens = ScreenQueue<AppSheet, AppNotice>()
    @Published var path: [Route] = []
    /// The demo is on the screen, in place of everything else.
    @Published var showsDemo = false
    /// A real request ended the demo. The home screen says it once.
    @Published var demoWasStopped = false
    /// Opens the demo. Nil: no button offers it.
    private(set) var openDemo: (() -> Void)?

    /// The cards that the owner closed with no answer. They do not open again by themselves.
    var closedCards: Set<String> = []
    var lastPushProblem: String?
    var asksChannel = false
    private var watches: Set<AnyCancellable> = []

    init() {
        Keys.finishReplacing()
        reloadKeys()
        engine.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &watches)
        engine.$waiting.sink { [weak self] in
            self?.showCount($0)
            self?.stopDemo(for: $0)
        }.store(in: &watches)
        openDemo = { [weak self] in self?.startDemo() }
    }

    /// Everything that the home screen and its pages show now.
    func home(at now: Date = Date()) -> HomeSnapshot {
        engine.snapshot(keys: keys, keyReading: keyReading, words: words, notices: notices,
                        app: AppLife(version: ReleaseVersion.app.text, build: AppBuild.current, began: AppBuild.profileStart), time: TimeWords(now: now))
    }

    // MARK: While the app is in front

    /// Runs as long as the app is in front.
    func run() async {
        async let settings: Void = checkNotices()
        reloadKeys(inFront: true)
        Banners.sweepExpired()
        Task { await engine.cameToFront() }
        askChannel()
        _ = await settings
        var seconds = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            seconds += 1
            engine.sweep()
            guard seconds % 4 == 0, !Task.isCancelled else { continue }
            Banners.sweepExpired()
            reloadKeys(inFront: true)
            // The next look comes in time, so nothing waits for a slow relay.
            Task { await engine.refresh(again: false) }
        }
    }

    /// Pull to refresh, and `Try again`.
    func refresh() async {
        reloadKeys(inFront: true)
        await engine.refresh()
    }

    // MARK: Setup

    /// With no relay, the last screen has nothing to say, so the setup is over.
    func skip(_ step: SetupStep) {
        changeSetup { $0.skipped.insert(step) }
        if home().setup?.isEmpty == true { finishSetup() }
    }

    /// `Done` on the last screen, or the owner closed the setup.
    func finishSetup() { changeSetup { $0.isOpen = false } }

    /// Settings, `Set up again`. Every step can be done now, also one that was skipped.
    func setUpAgain() {
        path = []
        changeSetup { $0 = SetupState(isOpen: true) }
    }

    private func changeSetup(_ change: (inout SetupState) -> Void) {
        var s = Store.setup ?? SetupState()
        change(&s)
        objectWillChange.send()
        Store.setup = s
    }

    // MARK: Buttons of the status and of a notice

    func perform(_ action: HomeStatus.Action) {
        switch action {
        case .replaceKeys: screens.show(.replaceKeys(nil))
        case .replaceAgain(let keys): screens.show(.replaceKeys(keys))
        case .makeKeys: Task { await makeMissingKeys() }
        case .showKey(let name): path = [.key(name)]
        case .pair: screens.show(.scan)
        case .tryDemo: openDemo?()
        case .updateHelp, .showVersions: path = [.versions]
        case .openTestFlight: open("itms-beta://")
        case .openAppStore: open("itms-apps://apps.apple.com")
        case .allowNotifications: Task { await allowNotices() }
        case .openSettings: open(UIApplication.openNotificationSettingsURLString)
        case .tryAgain: Task { await refresh() }
        case .sendAddress(let rk): Task { await engine.sendAddress(rk: rk) }
        case .sendKeys(let rk): Task { await engine.sendKeys(to: rk) }
        case .installKeys: path = [.installKeys]
        case .installRelay: path = [.serverPage(.relay)]
        case .connectAgent: path = [.serverPage(.agent)]
        case .showRelay(let rk): path = [rk.map { .relay($0) } ?? .relays]
        }
    }

    private func open(_ link: String) {
        if let u = URL(string: link) { UIApplication.shared.open(u) }
    }

    func say(_ words: Words, _ button: HomeStatus.Button? = nil, detail: String? = nil, title: String? = nil) {
        screens.say(AppNotice(words: words, detail: detail, button: button, title: title))
    }
}

/// Runs the engine while the app is in front. Outside of the home screen, so a picture of that screen
/// asks no relay.
struct RunsInFront: ViewModifier {
    @EnvironmentObject var model: AppModel
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content.task(id: phase == .active) { if phase == .active { await model.run() } }
    }
}
