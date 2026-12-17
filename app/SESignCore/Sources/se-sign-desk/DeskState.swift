#if os(macOS)
import AppKit
import Foundation
import SESignCore
import SwiftUI

/// What the menu bar menu and the main window show: the paired relays, the keys, the YubiKey,
/// and the last requests. The poll loop sends its results here. Use it on the main thread only.
@MainActor
final class DeskState: ObservableObject {
    struct RelayInfo: Identifiable, Equatable {
        var id: String { rk }
        let name: String
        let url: String
        let rk: String
        /// nil: not polled yet.
        let reachable: Bool?
    }

    struct KeyInfo: Identifiable, Equatable {
        var id: String { name }
        let name: String
        let fingerprint: String
        let isEnclave: Bool
        var source: String { isEnclave ? "Touch ID" : "YubiKey" }
        var sourceLong: String { isEnclave ? "Mac Secure Enclave, Touch ID" : "YubiKey, through the ssh-agent" }
    }

    struct Recent: Identifiable, Equatable {
        let id = UUID()
        let time: Date
        /// The full log line, for example: build-vm git signature "Fix it": approved
        let line: String

        /// The title and the result, without the relay and the kind: "Fix it": approved
        var summary: String {
            guard let q = line.firstIndex(of: "\"") else { return line }
            return String(line[q...])
        }

        var color: Color {
            if line.hasSuffix(": approved") || line.contains(": approved ") { return Theme.online }
            if line.contains(": refused") || line.contains(": failed") { return Theme.danger }
            if line.contains("YubiKey missing") || line.contains("not loaded") { return Theme.warning }
            return Theme.idle
        }

        var timeText: String { Recent.timeFormat.string(from: time) }

        static let timeFormat: DateFormatter = {
            let f = DateFormatter()
            f.dateStyle = .none
            f.timeStyle = .short
            return f
        }()
    }

    let store: DeskStore
    @Published private(set) var device = "mac-desk"
    @Published private(set) var relays: [RelayInfo] = []
    @Published private(set) var keys: [KeyInfo] = []
    @Published private(set) var yubiKeyPlugged = false
    /// Newest last. At most `maxRecent`.
    @Published private(set) var recent: [Recent] = []
    @Published private(set) var polled = false
    private var reachable: [String: Bool] = [:]
    static let maxRecent = 50

    init(store: DeskStore) {
        self.store = store
        refresh()
    }

    /// Reads the paired relays, the keys, and the YubiKey again.
    func refresh() {
        let name = (try? String(contentsOf: store.dir.appendingPathComponent("device"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        set(\.device, name.isEmpty ? "mac-desk" : name)
        set(\.relays, store.relays.map {
            RelayInfo(name: $0.name, url: $0.url.absoluteString, rk: $0.rk, reachable: reachable[$0.rk])
        })
        set(\.keys, store.keys.map {
            KeyInfo(name: $0.name, fingerprint: (try? SSHPublicKey(line: $0.line))?.fingerprint ?? "?", isEnclave: $0.isEnclave)
        })
        set(\.yubiKeyPlugged, YubiKeyLoader.isPluggedIn())
    }

    /// Takes the result of one poll: the log lines and which relays answered.
    func record(_ lines: [String], reachable: [String: Bool]) {
        self.reachable = reachable
        if !polled { polled = true }
        let names = store.relays.map(\.name)
        // A request line starts with "<relay> " ("<relay>: " is a relay error or presence).
        let requests = lines.filter { l in names.contains { l.hasPrefix($0 + " ") } }
        if !requests.isEmpty {
            let now = Date()
            recent = Array((recent + requests.map { Recent(time: now, line: $0) }).suffix(Self.maxRecent))
        }
        refresh()
    }

    /// Publishes only a changed value, so the window does not redraw every poll.
    private func set<T: Equatable>(_ path: ReferenceWritableKeyPath<DeskState, T>, _ value: T) {
        if self[keyPath: path] != value { self[keyPath: path] = value }
    }

    enum Level { case online, idle, warning }

    /// The one-line status for the menu header and the window header.
    var status: (text: String, level: Level) {
        if relays.isEmpty { return ("No relays paired", .idle) }
        if !polled { return ("Starting", .idle) }
        let up = relays.filter { $0.reachable == true }.count
        let n = relays.count
        if up == n { return ("Watching \(n) \(n == 1 ? "relay" : "relays")", .online) }
        if up == 0 { return ("Cannot reach \(n == 1 ? "the relay" : "the relays")", .warning) }
        return ("Watching \(up) of \(n) relays", .warning)
    }

    static func color(_ l: Level) -> Color {
        switch l {
        case .online: return Theme.online
        case .idle: return Theme.idle
        case .warning: return Theme.warning
        }
    }

    static func color(reachable: Bool?) -> Color {
        switch reachable {
        case true?: return Theme.online
        case false?: return Theme.warning
        case nil: return Theme.idle
        }
    }

    static func reachText(_ reachable: Bool?) -> String {
        switch reachable {
        case true?: return "Connected"
        case false?: return "Cannot reach"
        case nil: return "Waiting"
        }
    }

    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}
#endif
