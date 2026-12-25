#if os(macOS)
import AppKit
import Foundation

/// Opening the app again (Finder, Spotlight, `open -a`) shows the main window. The main menu sends
/// its own commands here.
@MainActor
final class DeskAppDelegate: NSObject, NSApplicationDelegate {
    private let onReopen: @MainActor () -> Void
    private let onSettings: @MainActor () -> Void
    private let onQuit: @MainActor () -> Void

    init(onReopen: @escaping @MainActor () -> Void, onSettings: @escaping @MainActor () -> Void, onQuit: @escaping @MainActor () -> Void) {
        self.onReopen = onReopen
        self.onSettings = onSettings
        self.onQuit = onQuit
        super.init()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        onReopen()
        return false
    }

    @objc func showSettings(_ sender: Any?) { onSettings() }

    /// Not `terminate`: a restart for an update calls that, and must not wait for an answer.
    @objc func quitByHand(_ sender: Any?) { onQuit() }

    /// Closing the window does not quit the app. The desk keeps watching.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// A second launch of the app asks the running copy (often started by launchd) to show its
/// window: it posts "agent-sign.desk.show", and the running copy answers "agent-sign.desk.shown".
/// Both carry the new copy's nonce as the object string (userInfo can be dropped), so the new
/// copy takes only the answer to its own request.
enum DeskNotice {
    static let show = Notification.Name("agent-sign.desk.show")
    static let shown = Notification.Name("agent-sign.desk.shown")

    /// In the running copy: shows the window on each request, at most once a second.
    final class Listener: NSObject {
        private let onShow: @MainActor () -> Void
        private var last = Date.distantPast

        init(onShow: @escaping @MainActor () -> Void) {
            self.onShow = onShow
            super.init()
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(requested(_:)), name: DeskNotice.show,
                                                                object: nil, suspensionBehavior: .deliverImmediately)
        }

        @objc private func requested(_ n: Notification) {
            let now = Date()
            guard now.timeIntervalSince(last) >= 1 else { return }
            last = now
            let nonce = n.object as? String
            Task { @MainActor in
                self.onShow()
                DistributedNotificationCenter.default().postNotificationName(DeskNotice.shown, object: nonce, userInfo: nil,
                                                                             deliverImmediately: true)
            }
        }
    }

    private final class Waiter: NSObject {
        let nonce: String
        var shown = false
        init(nonce: String) { self.nonce = nonce }
        @objc func got(_ n: Notification) { if n.object as? String == nonce { shown = true } }
    }

    /// In the new copy: asks a running copy to show its window. True when one answered in time.
    static func showRunningCopy(wait: TimeInterval) -> Bool {
        let w = Waiter(nonce: UUID().uuidString)
        let c = DistributedNotificationCenter.default()
        c.addObserver(w, selector: #selector(Waiter.got(_:)), name: shown, object: w.nonce, suspensionBehavior: .deliverImmediately)
        defer { c.removeObserver(w) }
        let end = Date().addingTimeInterval(wait)
        while !w.shown, Date() < end {
            c.postNotificationName(show, object: w.nonce, userInfo: nil, deliverImmediately: true)
            let next = min(end, Date().addingTimeInterval(0.5))
            RunLoop.current.run(until: next)
            // run(until:) returns at once when the run loop has no source yet.
            if !w.shown, Date() < next { Thread.sleep(until: next) }
        }
        return w.shown
    }

    /// Starts the LaunchAgent's copy if it is loaded but stopped (after Quit). True on success.
    static func startLaunchAgent(label: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = ["kickstart", "gui/\(getuid())/\(label)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}
#endif
