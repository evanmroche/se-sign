#if os(macOS)
import AgentSignCore
import Foundation

/// The picture in the menu bar. The raw value is the name of its file.
enum MenuBarIcon: String, CaseIterable {
    case ready = "MenuBarIcon"
    case waiting = "MenuBarIcon-Waiting"
    case trouble = "MenuBarIcon-Trouble"
    case setup = "MenuBarIcon-Setup"
    case update = "MenuBarIcon-Update"
}

/// The worst thing that is wrong, and the one step for it. The overview has the reason.
struct DeskTrouble: Equatable {
    var level: StatusMark.Level
    var title: String
    var button: String
    var action: MenuAction

    /// nil: nothing is wrong.
    init?(_ desk: DeskSnapshot) {
        let away = desk.relays.filter { $0.reachable == false }
        if let path = desk.unreadableFile {
            self.init(.danger, "Agent Sign cannot read its files", "Show in Finder", .showFile(path))
        } else if desk.relays.isEmpty {
            self.init(.off, "Not set up yet", "Set up…", .open(.setup))
        } else if desk.keys.isEmpty {
            self.init(.off, "No keys yet", "Set up…", .open(.setup))
        } else if desk.keys.contains(where: \.dead) {
            self.init(.danger, "The Mac keys no longer work", "Show keys", .open(.keys))
        } else if let relay = desk.relays.first(where: \.unpaired) {
            self.init(.danger, "\(relay.name) no longer knows this Mac", "Pair again…", .open(.pair))
        } else if let relay = desk.fleet.newerRelay {
            self.init(.notice, "This Mac is too old for \(relay)", "Update everything", .updateAll)
        } else if away.count > 1, away.count == desk.relays.count {
            self.init(.notice, "Cannot reach your relays", "Try again", .tryAgain)
        } else if let relay = away.first {
            self.init(.notice, "Cannot reach \(relay.name)", "Try again", .tryAgain)
        } else {
            return nil
        }
    }

    private init(_ level: StatusMark.Level, _ title: String, _ button: String, _ action: MenuAction) {
        (self.level, self.title, self.button, self.action) = (level, title, button, action)
    }
}

/// What the desk says first: the top line of the menu, the icon, and its label.
struct DeskHeadline: Equatable {
    /// nil: a request waits, and the words say it.
    var level: StatusMark.Level?
    var title: String
    var icon: MenuBarIcon
    /// The tooltip of the icon, and what VoiceOver says for it.
    var label: String

    /// A waiting request comes before every trouble: it has a minute, and the trouble does not.
    init(_ desk: DeskSnapshot) {
        let waiting = desk.waiting.count
        if waiting > 0 {
            (level, title, icon) = (nil, waiting == 1 ? "1 request waits" : "\(waiting) requests wait", .waiting)
        } else if let t = DeskTrouble(desk) {
            (level, title, icon) = (t.level, t.title, t.level == .off ? .setup : .trouble)
        } else if !desk.polled {
            (level, title, icon) = (.checking, "Starting", .ready)
        } else {
            (level, title, icon) = (.ok, "Ready", desk.fleet.readyUpdate == nil ? .ready : .update)
        }
        if icon == .update, let v = desk.fleet.readyUpdate {
            label = "Agent Sign, update \(v) is ready"
        } else {
            // Our own name keeps its capital.
            label = "Agent Sign Desk, " + (title.hasPrefix("Agent Sign") ? title : title.prefix(1).lowercased() + title.dropFirst())
        }
    }
}

enum MenuAction: Equatable {
    case showRequest, open(DeskPlace), updateAll, tryAgain, showFile(String), settings, quit
}

/// One line of the menu, as a plain value.
enum MenuRow: Equatable {
    case separator
    case item(Item)

    struct Item: Equatable {
        var title: String
        /// The smaller gray line under the title.
        var second: String?
        var mark: StatusMark.Level?
        /// With Command.
        var key = ""
        /// It says how things are. The other items do something.
        var isState = false
        var action: MenuAction
    }
}

/// The menu for a state of the desk. It has only what needs the owner, so with nothing to do it is very
/// short. The rest is in the window. Only values go in and out, so a test reads it line by line.
enum DeskMenu {
    static func rows(_ desk: DeskSnapshot, now: Date, locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> [MenuRow] {
        let headline = DeskHeadline(desk), trouble = DeskTrouble(desk)
        var groups: [[MenuRow]] = [[.item(.init(title: headline.title, mark: headline.level, isState: true, action: .open(.overview)))]]
        if !desk.waiting.isEmpty {
            groups[0] += desk.waiting.enumerated().map { i, r in
                let left = "\(secondsLeft(r.expires, now)) s left"
                // Only the first one has a card, so only this one can show it.
                return .item(.init(title: i == 0 ? "Show request, \(left)" : "Then, \(left)", second: r.act, action: i == 0 ? .showRequest : .open(.overview)))
            }
            if let t = trouble { groups.append([.item(.init(title: t.title, mark: t.level, isState: true, action: .open(.overview))), .item(.init(title: t.button, action: t.action))]) }
        } else if let t = trouble {
            groups[0].append(.item(.init(title: t.button, action: t.action)))
        }
        groups.append(update(desk, ListTime(now: now, locale: locale, timeZone: timeZone)))
        groups.append([.item(.init(title: "Open Agent Sign Desk", key: "0", action: .open(.overview))), .item(.init(title: "Settings…", key: ",", action: .settings))])
        groups.append([.item(.init(title: "Quit Agent Sign Desk", key: "q", action: .quit))])
        return Array(groups.filter { !$0.isEmpty }.joined(separator: [.separator]))
    }

    /// Whole seconds, and never more than there are.
    static func secondsLeft(_ end: Date, _ now: Date) -> Int { max(0, Int(end.timeIntervalSince(now))) }

    /// Only an update that needs the owner, and not while a request waits or this Mac is too old: those
    /// say it already.
    private static func update(_ desk: DeskSnapshot, _ time: ListTime) -> [MenuRow] {
        guard desk.waiting.isEmpty, desk.fleet.newerRelay == nil else { return [] }
        if let v = desk.fleet.readyUpdate { return [.item(.init(title: "Install update \(v)", action: .updateAll))] }
        guard let n = FleetText.notice(desk.fleet, time), n.kind == .needsYou else { return [] }
        return [.item(.init(title: n.title, second: n.second, mark: StatusMark.Level(n.tone), action: .open(n.part.map { .part($0) } ?? .updates)))]
    }
}

extension DeskSnapshot {
    /// A key or a relay is missing, so no request can be answered.
    var needsSetup: Bool { unreadableFile == nil && (relays.isEmpty || keys.isEmpty) }
}

extension DeskSnapshot.YubiKeyInfo {
    /// Why no key can be deleted from the YubiKey now, and what to do. nil: one can.
    var noDelete: String? {
        if count == 0 { return "Plug in the YubiKey first." }
        if count > 1 { return "Leave only one YubiKey in first." }
        return hasYkman == false ? "Install ykman first." : nil
    }

    private var several: String { "\(count == 2 ? "Two" : "\(count)") YubiKeys are plugged in" }

    /// The state in the settings, with the serial.
    var long: (level: StatusMark.Level, title: String, second: String) {
        switch count {
        case 0: return (.off, "YubiKey", "Not plugged in")
        case 1: return (.ok, "YubiKey", serial.map { "Plugged in, serial \($0)" } ?? "Plugged in")
        default: return (.notice, several, "Leave only one in to make or delete keys.")
        }
    }
}
#endif
