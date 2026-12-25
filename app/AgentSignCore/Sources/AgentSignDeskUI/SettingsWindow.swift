#if os(macOS)
import AgentSignCore
import AppKit
import Combine
import SwiftUI

/// The pages of the settings. A new page needs a case, its symbol, and its form.
enum SettingsTab: String, CaseIterable {
    case general, yubiKey, phone

    var title: String {
        switch self {
        case .general: return "General"
        case .yubiKey: return "YubiKey"
        case .phone: return "iPhone app"
        }
    }

    var symbol: Symbols {
        switch self {
        case .general: return .settings
        case .yubiKey: return .yubiKey
        case .phone: return .iPhone
        }
    }
}

/// The settings, in a window of their own. It opens on the last page.
@MainActor
public final class SettingsWindowController {
    static let title = "Agent Sign Desk Settings"
    private static let tabKey = "settingsTab"
    private let model: DeskModel
    private let shortcut: RequestShortcut
    private let open: @MainActor (DeskPlace) -> Void
    let sheets = PhoneSheets()
    private(set) var window: NSWindow?
    private var changes: AnyCancellable?
    private var toolbar: SettingsToolbar?
    private var host: NSHostingController<SettingsView>?
    private var closeObserver: NSObjectProtocol?

    public init(model: DeskModel, shortcut: RequestShortcut, open: @escaping @MainActor (DeskPlace) -> Void) {
        (self.model, self.shortcut, self.open) = (model, shortcut, open)
    }

    public func show() {
        model.actions.refresh()
        // Another app can have let go of it.
        shortcut.apply()
        prepare()
        NSApp.activate()
        window?.orderFrontRegardless()
        window?.makeKeyAndOrderFront(nil)
    }

    /// The page of the iPhone app, also with the sheet for a new upload key.
    public func showPhone(addKey: Bool) {
        UserDefaults.standard.set(SettingsTab.phone.rawValue, forKey: Self.tabKey)
        show()
        select(.phone)
        if addKey { sheets.open = .addKey }
    }

    /// Makes the window, not on the screen yet.
    func prepare() {
        guard window == nil else { return }
        let tab = UserDefaults.standard.string(forKey: Self.tabKey).flatMap(SettingsTab.init) ?? .general
        let host = NSHostingController(rootView: page(tab))
        host.sizingOptions = [.preferredContentSize]
        let w = NSWindow(contentViewController: host)
        w.styleMask = [.titled, .closable, .miniaturizable]
        w.title = Self.title
        w.isReleasedWhenClosed = false
        let bar = SettingsToolbar(selected: tab) { [weak self] in self?.select($0) }
        bar.attach(to: w)
        w.setContentSize(host.view.fittingSize)
        w.center()
        // Deletes stay allowed only while the owner can see the switch.
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { _ in
            DeskSettings.turnOffYubiKeyDelete()
        }
        (window, toolbar, self.host) = (w, bar, host)
        // This page gets groups or loses them, so the window follows, one turn later.
        changes = model.$snapshot.map(\.fleet.phone).removeDuplicates().dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.fit() }
        }
    }

    func select(_ tab: SettingsTab) {
        UserDefaults.standard.set(tab.rawValue, forKey: Self.tabKey)
        host?.rootView = page(tab)
        toolbar?.show(tab)
        fit()
    }

    private func fit() {
        guard let window, let host else { return }
        // The pages have different heights. The toolbar stays where it is.
        let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: host.view.fittingSize)).size
        window.setFrame(NSRect(x: window.frame.minX, y: window.frame.maxY - size.height, width: size.width, height: size.height), display: true)
    }

    private func page(_ tab: SettingsTab) -> SettingsView {
        SettingsView(model: model, shortcut: shortcut, tab: tab, open: open, sheets: sheets)
    }
}

/// The tabs, as in the settings of other Mac apps.
@MainActor
final class SettingsToolbar: NSObject, NSToolbarDelegate {
    private let toolbar = NSToolbar(identifier: "settings")
    private let selected: SettingsTab
    private let select: @MainActor (SettingsTab) -> Void

    init(selected: SettingsTab, select: @escaping @MainActor (SettingsTab) -> Void) {
        self.selected = selected
        self.select = select
    }

    func attach(to window: NSWindow) {
        toolbar.delegate = self
        toolbar.displayMode = .iconAndLabel
        toolbar.allowsUserCustomization = false
        window.toolbarStyle = .preference
        window.toolbar = toolbar
        toolbar.selectedItemIdentifier = .init(selected.rawValue)
    }

    func show(_ tab: SettingsTab) { toolbar.selectedItemIdentifier = .init(tab.rawValue) }

    private var identifiers: [NSToolbarItem.Identifier] { SettingsTab.allCases.map { .init($0.rawValue) } }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { identifiers }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let tab = SettingsTab(rawValue: id.rawValue) else { return nil }
        let i = NSToolbarItem(itemIdentifier: id)
        i.label = tab.title
        i.image = tab.symbol.picture(size: 17)
        i.target = self
        i.action = #selector(clicked(_:))
        return i
    }

    @objc private func clicked(_ i: NSToolbarItem) {
        if let tab = SettingsTab(rawValue: i.itemIdentifier.rawValue) { select(tab) }
    }
}

struct SettingsView: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var shortcut: RequestShortcut
    let tab: SettingsTab
    let open: @MainActor (DeskPlace) -> Void
    var sheets = PhoneSheets()
    static let width: CGFloat = 520

    var body: some View {
        Form {
            switch tab {
            case .general:
                GeneralSettings(desk: model.snapshot, actions: model.actions, shortcutTaken: shortcut.taken, open: open)
                UpdateSettings(fleet: model.snapshot.fleet, actions: model.actions)
            case .yubiKey: YubiKeySettings(yubiKey: model.snapshot.yubiKey, actions: model.actions)
            case .phone: PhoneSettings(phone: model.snapshot.fleet.phone, actions: model.actions, sheets: sheets)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .toggleStyle(.switch)
        .frame(width: Self.width)
        .background(FirstFocus())
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Takes the keyboard when the window opens. Else the first control gets it: in the settings a key that was
/// meant for another app would change the name, and a page would scroll to its first row.
struct FirstFocus: NSViewRepresentable {
    final class View: NSView {
        override var acceptsFirstResponder: Bool { true }
        // Tab goes past it.
        override var canBecomeKeyView: Bool { false }
        override func viewDidMoveToWindow() { window?.initialFirstResponder = self }
    }

    func makeNSView(context: Context) -> View { View() }
    func updateNSView(_ v: View, context: Context) {}
}

private struct GeneralSettings: View {
    let desk: DeskSnapshot
    let actions: DeskActions
    let shortcutTaken: Bool
    let open: @MainActor (DeskPlace) -> Void
    @AppStorage(DeskSettings.showMenuBarIconKey) private var showIcon = true
    @AppStorage(DeskSettings.soundKey) private var sound = true
    @AppStorage(DeskSettings.shortcutKey) private var shortcut = false
    @AppStorage(DeskSettings.showDetailsKey) private var showDetails = false

    var body: some View {
        Section {
            // Without the icon, this is the only way back.
            SettingSwitch("Show in menu bar", showIcon ? nil : "Open Agent Sign Desk again to see its window.", on: $showIcon)
            SettingSwitch("Play a sound for a request", on: $sound)
            SettingSwitch("Shortcut for “Show request”", "Control-Option-Command-S",
                          problem: shortcutTaken ? "It does not work now, because another app uses this shortcut. Turn it off there, or use Show request in the menu." : nil, on: $shortcut)
            SettingSwitch("Always show details", on: $showDetails)
        }
        Section {
            DeviceNameRow(saved: desk.device, save: actions.setDeviceName)
            Button { open(.updates) } label: {
                LabeledContent {
                    HStack(spacing: Theme.Space.s) {
                        Text(verbatim: FleetText.version(desk.version)).textRole(.note).monospacedDigit()
                        Icon(.opensPage, .accessory, color: Theme.Ink.secondary)
                    }
                } label: {
                    Text("Version").textRole(.row)
                }
                .contentShape(HitArea(margin: Theme.Space.s))
            }
            .buttonStyle(DimStyle())
            LabeledContent {
                Button("Quit") { DeskQuit.quit(waiting: desk.waiting.count) }
                    .accessibilityLabel("Quit Agent Sign Desk")
            } label: {
                SettingText("Quit Agent Sign Desk", "Requests then go to your other devices only.")
            }
        } header: {
            Text("This Mac").textRole(.groupHeader)
        }
    }
}

/// The name that relays show for this Mac. It saves with Return, or when the field loses the keyboard.
private struct DeviceNameRow: View {
    let saved: String
    let save: @MainActor (String) -> String?
    @State private var name: String
    @State private var problem: String?
    @FocusState private var focused: Bool

    init(saved: String, save: @escaping @MainActor (String) -> String?) {
        self.saved = saved
        self.save = save
        _name = State(initialValue: saved)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack(spacing: Theme.Space.m) {
                Text("Name for relays").textRole(.row).fixedSize().accessibilityHidden(true)
                TextField("Name for relays", text: $name)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .textRole(.row)
                    .frame(maxWidth: 220)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .focused($focused)
                    .onSubmit(store)
            }
            SettingText(nil, "A change reaches a relay when you pair it again.", problem: problem)
        }
        .onChange(of: focused) { _, now in if !now { store() } }
        .onChange(of: saved) { _, new in if !focused { name = new } }
    }

    private func store() {
        guard name != saved else {
            problem = nil
            return
        }
        problem = save(name)
    }
}

private struct YubiKeySettings: View {
    let yubiKey: DeskSnapshot.YubiKeyInfo
    let actions: DeskActions
    @AppStorage(DeskSettings.allowYubiKeyDeleteKey) private var allowDelete = false

    var body: some View {
        let state = yubiKey.long
        Section {
            MarkedRow(level: state.level, title: state.title, second: state.second)
            if yubiKey.hasYkman == true {
                MarkedRow(level: .ok, title: "ykman", second: "Installed")
            } else if yubiKey.hasYkman == false {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    MarkedRow(level: .off, title: "ykman is not installed", second: "Agent Sign needs it to make or delete keys on the YubiKey.")
                    CommandRow("brew install ykman").padding(.leading, Theme.Size.leadColumn + Theme.Size.leadGap)
                }
            }
        }
        .onAppear { actions.readYubiKey() }
        Section {
            let why = yubiKey.noDelete
            SettingSwitch("Allow deleting keys from the YubiKey", why ?? "A delete cannot be undone.", on: why == nil ? $allowDelete : .constant(false))
                .disabled(why != nil)
        }
    }
}

private struct MarkedRow: View {
    let level: StatusMark.Level
    let title: String
    let second: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Size.leadGap) {
            StatusMark(level)
            SettingText(title, second)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The name of a setting, and what it does.
private struct SettingText: View {
    private let title: String?
    private let second: String?
    private let problem: String?

    init(_ title: String?, _ second: String? = nil, problem: String? = nil) {
        (self.title, self.second, self.problem) = (title, second, problem)
    }

    var spoken: String { [title, second, problem].compactMap { $0 }.joined(separator: ", ") }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title { Text(verbatim: title).textRole(.row) }
            if let second { Text(verbatim: second).textRole(.note) }
            if let problem {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
                    Icon(.notice, .text, color: Theme.Dot.warning)
                    Text(verbatim: problem)
                }
                .textRole(.note, color: Theme.Ink.warning)
                .padding(.top, Theme.Space.xs)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A setting that is on or off, with its name for VoiceOver.
struct SettingSwitch: View {
    private let text: SettingText
    @Binding private var on: Bool

    init(_ title: String, _ second: String? = nil, problem: String? = nil, on: Binding<Bool>) {
        text = SettingText(title, second, problem: problem)
        _on = on
    }

    var body: some View {
        // The form of the system draws the words as another element, and the switch then has no name.
        Toggle(isOn: $on) { text.accessibilityHidden(true) }.tint(Theme.Switch.on).accessibilityLabel(Text(verbatim: text.spoken))
    }
}
#endif
