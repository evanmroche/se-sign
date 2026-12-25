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
        i.image = NSImage(systemSymbolName: tab.symbol.rawValue, accessibilityDescription: nil)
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
            case .general: GeneralSettings(desk: model.snapshot, actions: model.actions, shortcutTaken: shortcut.taken, open: open)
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

/// Takes the keyboard when the window opens. Else the field with the name gets it, and a key that was
/// meant for another app changes the name.
private struct FirstFocus: NSViewRepresentable {
    final class View: NSView {
        override var acceptsFirstResponder: Bool { true }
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
            SettingSwitch("Show in menu bar", "If the icon is missing, check System Settings, Menu Bar, Allow in the Menu Bar."
                + (showIcon ? "" : " Open Agent Sign Desk again to see its window."), on: $showIcon)
            SettingSwitch("Play a sound for a request", on: $sound)
            SettingSwitch("Shortcut for “Show request”", "Control-Option-Command-S gives the waiting card the keyboard. It answers nothing.",
                          problem: shortcutTaken ? "Another app uses this shortcut." : nil, on: $shortcut)
            SettingSwitch("Always show details", "Opens every request with fingerprints, folders and the whole message. Warnings always show.",
                          on: $showDetails)
        }
        Section {
            DeviceNameRow(saved: desk.device, save: actions.setDeviceName)
            Button { open(.updates) } label: {
                LabeledContent {
                    HStack(spacing: Theme.Space.s) {
                        Text(verbatim: FleetText.version(desk.version)).textRole(.note).monospacedDigit()
                        Image(.opensPage).textRole(.note).accessibilityHidden(true)
                    }
                } label: {
                    Text("Version").textRole(.row)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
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
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Theme.Space.m) {
                Text("Name for relays").textRole(.row).fixedSize().accessibilityHidden(true)
                TextField("Name for relays", text: $name)
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .multilineTextAlignment(.trailing)
                    .textRole(.note)
                    .focused($focused)
                    .onSubmit(store)
            }
            SettingText(nil, "Relays show this name. A change reaches a relay when you pair it again.", problem: problem)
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
                MarkedRow(level: .off, title: "ykman is not installed", second: "Agent Sign needs it to make or delete keys on the YubiKey.")
                CommandRow("brew install ykman").padding(.leading, Theme.Size.leadColumn + Theme.Size.leadGap)
            }
        }
        .onAppear { actions.readYubiKey() }
        Section {
            SettingSwitch("Allow deleting keys from the YubiKey", "A delete cannot be undone. This turns off after one delete, and when the window closes.",
                          on: $allowDelete)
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

/// A command that the owner types, with a copy button.
private struct CommandRow: View {
    let command: String
    init(_ command: String) { self.command = command }

    var body: some View {
        HStack {
            Text(verbatim: command).textRole(.value, mono: true).textSelection(.enabled)
            Spacer(minLength: 0)
            Button { DeskPasteboard.copy(command) } label: { Image(.copy).foregroundStyle(Theme.Ink.link) }
                .buttonStyle(PressStyle())
                .accessibilityLabel("Copy the command")
        }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title { Text(verbatim: title).textRole(.row) }
            if let second { Text(verbatim: second).textRole(.note) }
            if let problem { Text(verbatim: problem).textRole(.note, color: Theme.Ink.warning) }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct SettingSwitch: View {
    private let text: SettingText
    @Binding private var on: Bool

    init(_ title: String, _ second: String? = nil, problem: String? = nil, on: Binding<Bool>) {
        text = SettingText(title, second, problem: problem)
        _on = on
    }

    var body: some View {
        Toggle(isOn: $on) { text }.tint(Theme.Switch.on)
    }
}
#endif
