#if os(macOS)
import AppKit
import Foundation
import SESignCore
import SwiftUI

/// The main window, "SE Sign Desk". Closing it does not quit: the desk keeps watching.
@MainActor
final class DeskWindowController {
    private let state: DeskState
    private let updater: Updater
    private var window: NSWindow?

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
            w.title = "SE Sign Desk"
            w.isReleasedWhenClosed = false
            let host = NSHostingController(rootView: DeskWindowView(state: state, updater: updater))
            // Keep the window's size; the view only sets a minimum.
            host.sizingOptions = [.minSize]
            w.contentViewController = host
            w.setContentSize(NSSize(width: 520, height: 560))
            w.center()
            w.setFrameAutosaveName("SE Sign Desk")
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
            row { Text("No relays paired. Run se-sign-desk pair.").foregroundStyle(.secondary) }
        }
        ForEach(Array(state.relays.enumerated()), id: \.element.id) { i, r in
            if i > 0 { Hairline() }
            row {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        StatusDot(DeskState.color(reachable: r.reachable))
                        Text(r.name).fontWeight(.medium)
                        Spacer(minLength: 0)
                        Text(DeskState.reachText(r.reachable)).font(.callout).foregroundStyle(.secondary)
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
                    }
                    if showDetails { MonoLine(text: k.fingerprint) }
                }
            }
        }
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
                Text("When it is off, open SE Sign Desk again to see this window.")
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
                Button("Quit SE Sign Desk") { NSApp.terminate(nil) }
            }
        }
    }

    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.rowPadding)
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
