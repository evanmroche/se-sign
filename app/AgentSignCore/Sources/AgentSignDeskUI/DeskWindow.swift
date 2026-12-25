#if os(macOS)
import AgentSignCore
import AppKit
import Combine
import SwiftUI

/// A place in the main window that another screen can open.
public enum DeskPlace: Equatable {
    case overview, history, relays, keys, hosts, updates
    /// The steps of the first start, also after the owner skipped them.
    case setup
    /// The sheet that pairs a relay, on the page of the relays.
    case pair
    /// A relay, by its rk.
    case relay(String)
    /// An entry of the history.
    case entry(UUID)
    /// A part on the page of the updates, by its ID.
    case part(String)
}

/// The pages, in the order of the sidebar and of Command-1 to Command-6.
enum DeskTab: String, CaseIterable, Identifiable {
    case overview, history, relays, keys, hosts, updates

    var id: Self { self }

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .history: return "History"
        case .relays: return "Relays"
        case .keys: return "Keys"
        case .hosts: return "Trusted hosts"
        case .updates: return "Updates"
        }
    }

    var symbol: Symbols {
        switch self {
        case .overview: return .overview
        case .history: return .history
        case .relays: return .relay
        case .keys: return .key
        case .hosts: return .trustedHost
        case .updates: return .update
        }
    }

    /// The number beside the name.
    func count(_ desk: DeskSnapshot, now: Date = Date()) -> Int? {
        func cannotRead(_ file: String) -> Bool { desk.unreadableFile.map { ($0 as NSString).lastPathComponent == "\(file).json" } == true }
        switch self {
        case .overview, .history: return nil
        // 0 says that they are gone. A file that cannot be read says nothing.
        case .relays: return cannotRead("relays") ? nil : desk.relays.count
        case .keys: return cannotRead("keys") ? nil : desk.keys.count
        case .hosts: return cannotRead("pins") ? nil : Set(desk.hosts.map(\.name)).count
        case .updates:
            let open = FleetText.count(desk.fleet, ListTime(now: now, locale: .current, timeZone: .current))
            return open == 0 ? nil : open
        }
    }
}

/// Which page shows, and which of its rows are open.
@MainActor
final class DeskNavigation: ObservableObject {
    @Published var tab: DeskTab
    /// The IDs of the open rows, of every page.
    @Published var open: Set<String>
    /// The window shows the sheet over any page, and sets this back.
    @Published var wantsPairing = false
    /// The end of an update that the overview has shown. It says it until the window closes.
    @Published var seenUpdate: Date?

    init(_ tab: DeskTab = .overview, open: Set<String> = []) {
        self.tab = tab
        self.open = open
    }

    static func relayRow(_ rk: String) -> String { "relay.\(rk)" }
    static func partRow(_ id: String) -> String { "part.\(id)" }
    static func historyRow(_ id: UUID) -> String { "history.\(id)" }

    func toggle(_ row: String) {
        if open.remove(row) == nil { open.insert(row) }
    }

    func go(_ place: DeskPlace) {
        switch place {
        case .overview: tab = .overview
        case .setup:
            DeskSettings.startSetup()
            tab = .overview
        case .history: tab = .history
        case .relays: tab = .relays
        case .keys: tab = .keys
        case .hosts: tab = .hosts
        case .updates: tab = .updates
        case .pair:
            tab = .relays
            wantsPairing = true
        case .relay(let rk):
            tab = .relays
            open.insert(Self.relayRow(rk))
        case .entry(let id):
            tab = .history
            open.insert(Self.historyRow(id))
        case .part(let id):
            tab = .updates
            open.insert(Self.partRow(id))
        }
    }
}

/// The main window, "Agent Sign Desk". Closing it does not quit: the desk keeps watching.
@MainActor
public final class DeskWindowController {
    private let model: DeskModel
    let navigation = DeskNavigation()
    private(set) var window: NSWindow?
    private var closeObserver: NSObjectProtocol?

    public init(model: DeskModel) {
        self.model = model
    }

    /// Without a place, a window that is on the screen stays on its page, and another one opens on
    /// the overview.
    public func show(_ place: DeskPlace? = nil) {
        model.actions.refresh()
        prepare()
        if let place { navigation.go(place) } else if window?.isVisible != true { navigation.go(.overview) }
        // launchd started this copy, so macOS 14 may not let it take focus: bring the window
        // to the front in any case.
        NSApp.activate()
        window?.orderFrontRegardless()
        window?.makeKeyAndOrderFront(nil)
    }

    private static let restartKey = "windowBeforeRestart"
    /// A restart takes seconds. What is older comes from one that did not happen.
    static let restartTime: TimeInterval = 300

    /// Before a restart for an update: remembers an open window.
    public func keepForRestart(in defaults: UserDefaults = .standard, now: Date = Date()) {
        guard let window, window.isVisible else { return }
        defaults.set(["at": now.timeIntervalSince1970, "front": window.isKeyWindow ? 1 : 0], forKey: Self.restartKey)
    }

    /// After that restart: opens the window again on the updates. It never takes the keyboard, and it
    /// goes over other windows only when it had the keyboard before.
    public func showAfterRestart(from defaults: UserDefaults = .standard, now: Date = Date()) {
        guard let kept = defaults.dictionary(forKey: Self.restartKey) as? [String: Double] else { return }
        defaults.removeObject(forKey: Self.restartKey)
        guard let at = kept["at"], (0..<Self.restartTime).contains(now.timeIntervalSince1970 - at) else { return }
        model.actions.refresh()
        prepare()
        navigation.go(.updates)
        if kept["front"] == 1 { window?.orderFrontRegardless() } else { window?.orderFront(nil) }
    }

    /// Makes the window, not on the screen yet.
    func prepare() {
        guard window == nil else { return }
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: Theme.Desk.window), styleMask: Self.style, backing: .buffered, defer: false)
        Self.dress(w)
        w.isReleasedWhenClosed = false
        let host = NSHostingController(rootView: DeskWindowView(model: model, navigation: navigation))
        // The window keeps its size. The view only sets the smallest one.
        host.sizingOptions = [.minSize]
        w.contentViewController = host
        w.setContentSize(Theme.Desk.window)
        w.center()
        // It keeps the last size and place. The name is not the one of older versions, whose window
        // was narrow.
        w.setFrameAutosaveName("Agent Sign Desk pages")
        // A closed window must not leave YubiKey deletes allowed, also with a dialog open.
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w,
                                                               queue: .main) { [weak self] _ in
            DeskSettings.turnOffYubiKeyDelete()
            MainActor.assumeIsolated {
                guard let self else { return }
                self.navigation.seenUpdate = self.model.snapshot.fleet.doneAt
            }
        }
        window = w
    }

    static let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]

    /// The sidebar goes up to the top edge, and the page has its own title.
    static func dress(_ w: NSWindow) {
        w.title = "Agent Sign Desk"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
    }
}

private struct SidebarRow: View {
    @Environment(\.controlActiveState) private var window
    let tab: DeskTab
    let count: Int?
    /// It is the selected row, and the keyboard is in the list.
    let hasKeyboard: Bool

    var body: some View {
        // The system draws the selection blue then, else gray.
        let onBlue = hasKeyboard && window == .key
        HStack(spacing: Theme.Space.s) {
            Image(tab.symbol).foregroundStyle(onBlue ? Theme.Fill.onAccent : Theme.Ink.secondary).frame(width: Theme.Size.leadColumn).accessibilityHidden(true)
            Text(verbatim: tab.title).foregroundStyle(onBlue ? Theme.Fill.onAccent : Theme.Ink.primary)
            Spacer(minLength: 0)
            if let count { Text(verbatim: "\(count)").monospacedDigit().foregroundStyle(onBlue ? Theme.Fill.onAccent : Theme.Ink.secondary) }
        }
        .accessibilityElement(children: .combine)
    }
}

/// The window's content: the sidebar and the page.
struct DeskWindowView: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var navigation: DeskNavigation
    @Environment(\.now) private var now
    @FocusState private var inSidebar: Bool

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: Binding { navigation.tab } set: { navigation.tab = $0 ?? navigation.tab }) {
                ForEach(DeskTab.allCases) { tab in
                    SidebarRow(tab: tab, count: tab.count(model.snapshot, now: now()), hasKeyboard: inSidebar && tab == navigation.tab).tag(tab)
                }
            }
            .focused($inSidebar)
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(Theme.Desk.sidebar)
        } detail: {
            page.background(Theme.background)
        }
        .sheet(isPresented: $navigation.wantsPairing) {
            PairSheet(desk: model.snapshot, actions: model.actions) { navigation.wantsPairing = false }.environmentObject(navigation)
        }
        // Else the first row of the page has the keyboard.
        .onAppear { inSidebar = true }
        .frame(minWidth: Theme.Desk.smallest.width, minHeight: Theme.Desk.smallest.height - Theme.Desk.titleBar)
        .environmentObject(navigation)
        .background(keys)
    }

    @ViewBuilder private var page: some View {
        let desk = model.snapshot, actions = model.actions
        switch navigation.tab {
        case .overview: OverviewPage(desk: desk, actions: actions)
        case .history: HistoryPage(history: desk.history, export: actions.exportHistory)
        case .relays: RelaysPage(desk: desk, actions: actions)
        case .keys: KeysPage(desk: desk, actions: actions)
        case .hosts: HostsPage(desk: desk, actions: actions)
        case .updates: UpdatesPage(desk: desk, actions: actions)
        }
    }

    /// Command-1 to Command-6, only while this window has the keyboard.
    private var keys: some View {
        ForEach(Array(DeskTab.allCases.enumerated()), id: \.element) { i, tab in
            Button("") { navigation.tab = tab }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
        }
        .opacity(0)
        .accessibilityHidden(true)
    }
}
#endif
