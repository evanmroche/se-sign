#if os(macOS)
import AppKit
import Foundation
import AgentSignCore
import SwiftUI

/// The main window, "Agent Sign Desk". Closing it does not quit: the desk keeps watching.
@MainActor
final class DeskWindowController {
    private let state: DeskState
    private let updater: Updater
    private var window: NSWindow?
    private var closeObserver: NSObjectProtocol?

    init(state: DeskState, updater: Updater) {
        self.state = state
        self.updater = updater
    }

    func show() {
        state.refresh()
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "Agent Sign Desk"
            w.isReleasedWhenClosed = false
            let host = NSHostingController(rootView: DeskWindowView(state: state, updater: updater))
            // Keep the window's size; the view only sets a minimum.
            host.sizingOptions = [.minSize]
            w.contentViewController = host
            w.setContentSize(NSSize(width: 520, height: 560))
            w.center()
            w.setFrameAutosaveName("Agent Sign Desk")
            // A closed window must not leave YubiKey deletes allowed, also with a dialog open.
            closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w,
                                                                   queue: .main) { _ in
                DeskSettings.turnOffYubiKeyDelete()
            }
            window = w
        }
        // launchd started this copy, so macOS 14 may not let it take focus: bring the window
        // to the front in any case.
        NSApp.activate()
        window?.orderFrontRegardless()
        window?.makeKeyAndOrderFront(nil)
    }
}

/// The window's content, in Tailscale's style: a header with the status, then grouped lists
/// under small gray labels. "Show details" adds URLs, fingerprints, and the full log lines.
struct DeskWindowView: View {
    @ObservedObject var state: DeskState
    @ObservedObject var updater: Updater
    @AppStorage(Theme.showDetailsKey) private var showDetails = false
    @AppStorage(Theme.showMenuBarIconKey) private var showMenuBarIcon = true
    @AppStorage(Updater.autoKey) private var autoUpdate = false
    @AppStorage(DeskSettings.allowYubiKeyDeleteKey) private var allowYubiKeyDelete = false
    /// Step 1 of a key change: the dialog that says what happens.
    @State private var confirming: DeskState.KeyAction?
    /// Step 2: the typed key name and the PIN.
    @State private var sheet: DeskState.KeyAction?
    @State private var showNewMacKey = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                section("Relays") { relays }
                section("Keys") { keys }
                section("Recent requests") { recent }
                section("Settings") { settings }
            }
            .padding(20)
        }
        .frame(minWidth: 420, minHeight: 380)
        .background(Theme.background)
        .alert(confirming?.title ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
               presenting: confirming) { a in
            Button("Continue", role: a.isDestructive ? ButtonRole.destructive : nil) {
                // After the dialog has closed, or the sheet may not show.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { sheet = a }
            }
            Button("Cancel", role: .cancel) {
                if case .deleteFromYubiKey = a { allowYubiKeyDelete = false }
            }
        } message: { a in
            Text(a.explanation)
        }
        .sheet(item: $sheet) { a in
            KeyActionSheet(action: a, state: state) {
                sheet = nil
                // The setting allows one try: a cancel counts too.
                if case .deleteFromYubiKey = a { allowYubiKeyDelete = false }
            }
        }
        .background(
            Color.clear.sheet(isPresented: $showNewMacKey) {
                NewMacKeySheet(state: state) { showNewMacKey = false }
            }
        )
    }

    private var header: some View {
        let status = state.status
        return HStack(spacing: 12) {
            DeskTile(size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.device).font(.title3.weight(.semibold))
                HStack(spacing: 6) {
                    StatusDot(DeskState.color(status.level))
                    Text(status.text).font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            DetailsToggle(on: $showDetails)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(title)
            GroupedList { content() }
        }
    }

    // MARK: - Relays

    @ViewBuilder private var relays: some View {
        if state.relays.isEmpty {
            row { Text("No relays paired. Run agent-sign-desk pair.").foregroundStyle(.secondary) }
        }
        ForEach(Array(state.relays.enumerated()), id: \.element.id) { i, r in
            if i > 0 { Hairline() }
            row {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        StatusDot(DeskState.color(reachable: r.reachable))
                        Text(r.name).fontWeight(.medium)
                        Spacer(minLength: 0)
                        Text(r.reachText).font(.callout).foregroundStyle(.secondary)
                    }
                    if showDetails {
                        MonoLine(text: r.url)
                        MonoLine(text: "rk \(r.rk)", copies: r.rk)
                    }
                }
            }
        }
    }

    // MARK: - Keys

    @ViewBuilder private var keys: some View {
        row {
            HStack(spacing: 8) {
                StatusDot(state.yubiKeyPlugged ? Theme.online : Theme.idle)
                Text("YubiKey").fontWeight(.medium)
                Spacer(minLength: 0)
                Text(state.yubiKeyPlugged ? "Plugged in" : "Not plugged in").font(.callout).foregroundStyle(.secondary)
            }
        }
        ForEach(state.keys) { k in
            Hairline()
            row {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Image(systemName: k.isEnclave ? "touchid" : "key.fill")
                            .foregroundStyle(.secondary).frame(width: 16)
                        Text(k.name).fontWeight(.medium)
                        Spacer(minLength: 0)
                        Text(showDetails ? k.sourceLong : k.source).font(.callout).foregroundStyle(.secondary)
                        keyMenu(k)
                    }
                    if showDetails { MonoLine(text: k.fingerprint) }
                }
            }
        }
        // YubiKey slots that Agent Sign holds no key for.
        ForEach(state.freeSlots) { s in
            Hairline()
            row {
                HStack(spacing: 8) {
                    Image(systemName: "key").foregroundStyle(.tertiary).frame(width: 16)
                    Text(s.name).foregroundStyle(.secondary)
                    Text("slot \(s.slot), \(s.inAgent ? "on the YubiKey" : "empty or not loaded")")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if s.inAgent {
                        Button("Add") { Task { @MainActor in await state.addFromYubiKey(s.name) } }
                            .help("Use the key in slot \(s.slot) as \(s.name)")
                            .disabled(state.keyBusy)
                    } else {
                        Button("Create on YubiKey\u{2026}") { confirming = .createOnYubiKey(s.name) }
                            .help("Make a key in slot \(s.slot), only if it is empty")
                            .disabled(state.keyBusy || !state.yubiKeyPlugged)
                    }
                }
            }
        }
        Hairline()
        row {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if state.keyBusy { ProgressView().controlSize(.small) }
                Text(state.keyMessage ?? "")
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("New Mac key\u{2026}") { showNewMacKey = true }
                    .disabled(state.keyBusy)
            }
        }
    }

    /// What the owner can do with a key: the rules decide (DeskKeyRules).
    @ViewBuilder private func keyMenu(_ k: DeskState.KeyInfo) -> some View {
        let actions = k.isEnclave
            ? DeskKeyRules.macActions()
            : DeskKeyRules.yubiKeyActions(inKeys: true, inAgent: state.agentYubiKeyNames.contains(k.name),
                                          allowDelete: allowYubiKeyDelete && k.slot != nil)
        Menu {
            ForEach(actions, id: \.self) { a in
                switch a {
                case .deleteMac:
                    Button("Delete\u{2026}", role: .destructive) { confirming = .deleteMac(k.name) }
                case .removeFromAgentSign:
                    Button("Remove from Agent Sign\u{2026}") { confirming = .removeYubiKey(k.name) }
                case .deleteFromYubiKey:
                    Button("Delete from YubiKey\u{2026}", role: .destructive) {
                        // Finds the YubiKey and checks its key first, so the dialog can name both.
                        Task { @MainActor in
                            if let a = await state.prepareDeleteFromYubiKey(k.name) { confirming = a }
                        }
                    }
                case .addFromYubiKey, .createOnYubiKey:
                    EmptyView()
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(state.keyBusy)
        .help("Key actions")
    }

    // MARK: - Recent requests

    @ViewBuilder private var recent: some View {
        let items = Array(state.recent.suffix(showDetails ? DeskState.maxRecent : 10).reversed())
        if items.isEmpty {
            row { Text("No requests yet.").foregroundStyle(.secondary) }
        }
        ForEach(Array(items.enumerated()), id: \.element.id) { i, r in
            if i > 0 { Hairline() }
            row {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    StatusDot(r.color)
                    Text(showDetails ? r.line : r.summary)
                        .font(showDetails ? .system(.callout, design: .monospaced) : .callout)
                        .lineLimit(showDetails ? nil : 1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(r.timeText).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: - Settings

    @ViewBuilder private var settings: some View {
        row {
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Show in menu bar", isOn: $showMenuBarIcon).toggleStyle(.switch)
                Text("When it is off, open Agent Sign Desk again to see this window.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Hairline()
        row {
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Show details", isOn: $showDetails).toggleStyle(.switch)
                Text("Shows URLs, fingerprints, and every row of a request.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Hairline()
        row {
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Allow deleting keys from the YubiKey", isOn: $allowYubiKeyDelete).toggleStyle(.switch)
                Text("Shows Delete from YubiKey on YubiKey keys. A delete cannot be undone. This turns itself off after each delete, when the window closes, and when the desk starts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Hairline()
        row {
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Install updates automatically", isOn: $autoUpdate).toggleStyle(.switch)
                    .disabled(!updater.canUpdate)
                Text("Checks the source every 6 hours. Builds a newer commit only when it follows the installed one and a trusted key signed it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Hairline()
        row {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(updater.summary)
                    if let note = updater.phoneNote { Text(note) }
                }
                .font(.caption).foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                if let c = updater.available {
                    Button("Install and restart") { Task { await updater.install(c) } }
                        .disabled(updater.busy)
                }
                Button("Check for updates") { Task { await updater.check() } }
                    .disabled(!updater.canUpdate || updater.busy)
            }
        }
        Hairline()
        row {
            HStack {
                Text("Stops the desk until you open it again.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Quit Agent Sign Desk") { NSApp.terminate(nil) }
            }
        }
    }

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.rowPadding)
    }
}

/// Step 2 of a key change: type the key name (the button stays off until it matches), then
/// the YubiKey PIN when the change needs it, then the result.
struct KeyActionSheet: View {
    enum Stage { case name, pin, running, done }

    let action: DeskState.KeyAction
    @ObservedObject var state: DeskState
    let onClose: () -> Void
    @State private var typed = ""
    @State private var pin = ""
    @State private var stage: Stage
    @State private var result = ""

    init(action: DeskState.KeyAction, state: DeskState, onClose: @escaping () -> Void) {
        self.action = action
        self.state = state
        self.onClose = onClose
        _stage = State(initialValue: action.needsTypedName ? .name : .pin)
    }

    private var nameMatches: Bool { KeyNames.confirmationMatches(typed: typed, name: action.keyName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(action.title).font(.headline)
            switch stage {
            case .name:
                Text("To confirm, type the key name: \(action.keyName)")
                TextField(action.keyName, text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .onSubmit { if nameMatches { next() } }
                buttons(action.needsPIN ? "Next" : action.button, enabled: nameMatches, destructive: !action.needsPIN) { next() }
            case .pin:
                Text(action.needsTypedName ? "Enter the YubiKey PIN." : "Enter the YubiKey PIN. Then touch the YubiKey when it blinks.")
                Text("The YubiKey locks after 3 wrong PINs.").font(.caption).foregroundStyle(.secondary)
                SecureField("YubiKey PIN", text: $pin)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if DeskKeyRules.isPlausiblePIN(pin) { run() } }
                buttons(action.button, enabled: DeskKeyRules.isPlausiblePIN(pin), destructive: action.isDestructive) { run() }
            case .running:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(action.runningText)
                }
            case .done:
                Text(verbatim: result)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Done") { onClose() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func buttons(_ title: String, enabled: Bool, destructive: Bool, _ go: @escaping () -> Void) -> some View {
        HStack {
            Spacer()
            Button("Cancel") { onClose() }.keyboardShortcut(.cancelAction)
            Button(title, role: destructive ? ButtonRole.destructive : nil) { go() }
                .keyboardShortcut(.defaultAction)
                .disabled(!enabled)
        }
    }

    private func next() {
        if action.needsPIN { stage = .pin } else { run() }
    }

    private func run() {
        let t = typed, p = pin
        pin = ""
        stage = .running
        Task { @MainActor in
            result = await state.perform(action, typed: t, pin: p)
            stage = .done
        }
    }
}

/// A new Mac Secure Enclave key: the kind and an optional label make the name.
struct NewMacKeySheet: View {
    @ObservedObject var state: DeskState
    let onClose: () -> Void
    @State private var kind: KeyKind = .login
    @State private var label = ""
    @State private var running = false
    @State private var result: String?

    private var name: Result<String, Error> {
        Result { try DeskKeyRules.newMacKeyName(kind: kind, label: label, existing: state.keys.map(\.name)) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Mac key").font(.headline)
            Picker("Kind", selection: $kind) {
                ForEach(DeskKeyRules.macKinds, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            TextField("Label (optional), for example work", text: $label)
                .textFieldStyle(.roundedBorder)
            switch name {
            case .success(let n): Text("Name: \(n)").font(.system(.callout, design: .monospaced))
            case .failure(let e): Text(verbatim: "\(e)").font(.callout).foregroundStyle(Theme.danger)
            }
            Text("The key lives in this Mac's Secure Enclave and cannot leave it. Each signature needs Touch ID. Agent Sign sends the new key to every paired relay.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let result {
                Text(verbatim: result).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if running { ProgressView().controlSize(.small) }
                Spacer()
                if result == nil {
                    Button("Cancel") { onClose() }.keyboardShortcut(.cancelAction).disabled(running)
                    Button("Create") { create() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(running || (try? name.get()) == nil)
                } else {
                    Button("Done") { onClose() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func create() {
        running = true
        let k = kind, l = label
        Task { @MainActor in
            result = await state.createMacKey(kind: k, label: l)
            running = false
        }
    }
}

/// A hairline between the rows of a grouped list.
struct Hairline: View {
    var body: some View {
        Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 12)
    }
}

/// A monospaced value, such as a URL or a fingerprint, with a copy button.
struct MonoLine: View {
    let text: String
    var copies: String?

    var body: some View {
        HStack(spacing: 6) {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Button {
                DeskState.copy(copies ?? text)
            } label: {
                Image(systemName: "doc.on.doc").font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Copy")
        }
    }
}
#endif
