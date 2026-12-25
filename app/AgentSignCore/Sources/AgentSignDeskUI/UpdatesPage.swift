#if os(macOS)
import AgentSignCore
import AppKit
import SwiftUI

/// Is every part on the same release, and if not, is there one step for the owner? One line for the whole
/// system, one row for each part, and the switch. `FleetText` has the words.
struct UpdatesPage: View {
    @EnvironmentObject private var navigation: DeskNavigation
    @Environment(\.now) private var now
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    @State private var details: UpdateDetails?
    let desk: DeskSnapshot
    let actions: DeskActions

    private var fleet: FleetSnapshot { desk.fleet }
    private var time: ListTime { ListTime(now: now(), locale: locale, timeZone: timeZone) }

    var body: some View {
        // Some words change with the time, for example when Apple takes long.
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            let time = time, line = FleetText.line(fleet, time)
            DeskPage("Updates", rows: fleet.parts.map { DeskNavigation.partRow($0.id) }) {
                DeskGroup("Versions") {
                    DeskRows(fleet.parts) { DeskNavigation.partRow($0.id) } row: { p in
                        PartRow(part: p, row: FleetText.row(p, in: fleet, time), time: time) { run($0, p) }
                    }
                }
                if !fleet.otherDevices.isEmpty { otherDevices }
                DeskGroup { automatic }
            } action: {
                Button("Check now") { actions.check() }
                    .keyboardShortcut("r")
                    .disabled(!fleet.canUpdate || fleet.busy || [.checking, .running, .waiting].contains(line.kind))
            } top: {
                UpdateLine(line: line, bar: FleetText.bar(fleet)) { run($0, nil) }
            }
        }
        .onAppear {
            // Later nothing opens under the pointer.
            if let p = FleetText.firstThatNeedsYou(fleet, time) { navigation.open.insert(DeskNavigation.partRow(p.id)) }
        }
        .onChange(of: fleet) { old, new in
            // A request comes first, also for the ears.
            guard desk.waiting.isEmpty else { return }
            for words in FleetText.news(from: old, to: new, time) { AccessibilityNotification.Announcement(words).post() }
        }
        .sheet(item: $details) { UpdateDetailsSheet(details: $0) }
    }

    private var otherDevices: some View {
        VStack(alignment: .leading, spacing: Theme.Size.groupHeaderGap) {
            DeskGroup("Other devices") {
                DeskRows(fleet.otherDevices) { "other.\($0.id)" } row: { d in
                    RowLabel(d.name, d.isMac ? "Updates itself" : "Updated from another Mac") { StatusMark(.off) } trailing: {
                        Text(verbatim: FleetText.version(d.version)).textRole(.note).monospacedDigit()
                    }
                    .padding(Theme.rowPadding)
                    .accessibilityElement(children: .combine)
                }
            }
            Text("Paired with your relays, but not updated from this Mac.").textRole(.note).padding(.leading, Theme.rowPadding.leading)
        }
    }

    private var automatic: some View {
        Toggle(isOn: Binding { fleet.automatic } set: { actions.setAutomatic($0) }) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Install updates automatically").textRole(.row)
                NameText(FleetText.automatic(fleet)).textRole(.note)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(.switch)
        .tint(Theme.Switch.on)
        .disabled(!fleet.canUpdate)
        .padding(Theme.rowPadding)
    }

    private func run(_ b: FleetButton, _ part: PartSnapshot?) {
        switch b.does {
        case .updateAll: actions.updateAll()
        case .check: actions.check()
        case .details: details = UpdateDetails(part, fleet, time)
        case .retry: if let part { actions.retry(part.id) }
        case .restart: actions.restart()
        case .send: actions.sendPhone()
        case .addKey: actions.showPhoneSettings(true)
        case .openSettings: actions.showPhoneSettings(false)
        case .pair: actions.showPairing()
        case .openAppStore: open("macappstore://apps.apple.com/app/id497799835")
        case .openAppStoreConnect: open("https://appstoreconnect.apple.com/apps")
        case .openXcode:
            if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode") {
                NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            }
        case .showBuildSettings: actions.showUpdateFile(.buildSettings)
        case .showDelivery: actions.showUpdateFile(.delivery)
        }
    }

    private func open(_ url: String) { URL(string: url).map { _ = NSWorkspace.shared.open($0) } }
}

/// The state of the whole system, with at most one button.
private struct UpdateLine: View {
    let line: FleetText.Line
    let bar: [Double]?
    let run: (FleetButton) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack(spacing: Theme.Space.m) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Size.leadGap) {
                    if let level = StatusMark.Level(line.tone) { StatusMark(level, in: .title).frame(width: Theme.Size.leadColumn) }
                    VStack(alignment: .leading, spacing: 2) {
                        VStack(alignment: .leading, spacing: 2) {
                            NameText(line.title).textRole(.status)
                            if !line.whole.isEmpty { NameText(line.whole).textRole(.value, color: Theme.Ink.secondary) }
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityAddTraits(.isHeader)
                        if let command = line.command { CommandRow(command).padding(.top, Theme.Space.s) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let b = line.button { button(b) }
            }
            if let bar { PartBar(bar) }
        }
        .padding(Theme.Space.m)
        .background(Theme.group, in: RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
    }

    @ViewBuilder private func button(_ b: FleetButton) -> some View {
        if b == .updateAll {
            Button(b.title) { run(b) }.buttonStyle(.borderedProminent).tint(Theme.Fill.accent).keyboardShortcut(.defaultAction)
        } else {
            Button(b.title) { run(b) }
        }
    }
}
#endif
