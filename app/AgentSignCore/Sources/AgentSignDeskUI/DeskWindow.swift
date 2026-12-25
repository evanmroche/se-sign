#if os(macOS)
import AppKit
import Foundation
import AgentSignCore
import SwiftUI

/// The main window, "Agent Sign Desk". Closing it does not quit: the desk keeps watching.
@MainActor
public final class DeskWindowController {
    private let model: DeskModel
    private var window: NSWindow?
    private var closeObserver: NSObjectProtocol?

    public init(model: DeskModel) {
        self.model = model
    }

    public func show() {
        model.actions.refresh()
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 560),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable],
                             backing: .buffered, defer: false)
            w.title = "Agent Sign Desk"
            w.isReleasedWhenClosed = false
            let host = NSHostingController(rootView: DeskWindowView(model: model))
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
    @ObservedObject var model: DeskModel
    @AppStorage(DeskSettings.showDetailsKey) private var showDetails = false
    @AppStorage(DeskSettings.showMenuBarIconKey) private var showMenuBarIcon = true
    @AppStorage(DeskSettings.allowYubiKeyDeleteKey) private var allowYubiKeyDelete = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                OverviewPage(desk: model.snapshot)
                RelaysPage(desk: model.snapshot)
                KeysPage(desk: model.snapshot, actions: model.actions)
                HistoryPage(desk: model.snapshot)
                DeskSection("Settings") { settings }
            }
            .padding(20)
        }
        .frame(minWidth: 420, minHeight: 380)
        .background(Theme.background)
    }

    @ViewBuilder private var settings: some View {
        DeskRow {
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Show in menu bar", isOn: $showMenuBarIcon).toggleStyle(.switch)
                Text("When it is off, open Agent Sign Desk again to see this window.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Hairline()
        DeskRow {
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Show details", isOn: $showDetails).toggleStyle(.switch)
                Text("Shows URLs, fingerprints, and every row of a request.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Hairline()
        DeskRow {
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Allow deleting keys from the YubiKey", isOn: $allowYubiKeyDelete).toggleStyle(.switch)
                Text("Shows Delete from YubiKey on YubiKey keys. A delete cannot be undone. This turns itself off after each delete, when the window closes, and when the desk starts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        Hairline()
        UpdatesPage(fleet: model.snapshot.fleet, actions: model.actions)
        Hairline()
        DeskRow {
            HStack {
                Text("Stops the desk until you open it again.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Quit Agent Sign Desk") { NSApp.terminate(nil) }
            }
        }
    }
}
#endif
