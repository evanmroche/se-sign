#if os(macOS)
import AgentSignCore
import Foundation

/// The picture in the menu bar. The raw value is the name of its file.
enum MenuBarIcon: String, CaseIterable {
    case ready = "MenuBarIcon"
    case waiting = "MenuBarIcon-Waiting"
    case trouble = "MenuBarIcon-Trouble"
    case setup = "MenuBarIcon-Setup"
}

/// What the desk says first: the top line of the menu, the icon, and its label.
struct DeskHeadline: Equatable {
    /// nil: a request waits, and the words say it.
    var level: StatusMark.Level?
    var title: String
    var icon: MenuBarIcon
    /// The title inside a sentence.
    var spoken: String

    /// A waiting request comes before every trouble: it has a minute, and the trouble does not.
    init(_ desk: DeskSnapshot) {
        let waiting = desk.waiting.count
        let away = desk.relays.filter { $0.reachable == false }
        if desk.relays.isEmpty {
            self.init(.off, "Pair a relay to start", .setup, "not set up")
        } else if waiting > 0 {
            let words = waiting == 1 ? "1 request waits" : "\(waiting) requests wait"
            self.init(nil, words, .waiting, words)
        } else if desk.unreadableFile != nil {
            self.init(.danger, "Agent Sign cannot read its files", .trouble, "cannot read its files")
        } else if desk.keys.contains(where: \.dead) {
            self.init(.danger, "The Mac keys no longer work", .trouble, "the Mac keys no longer work")
        } else if let relay = desk.relays.first(where: \.unpaired) {
            self.init(.danger, "Pair \(relay.name) again", .trouble, "pair \(relay.name) again")
        } else if let relay = desk.fleet.newerRelay {
            self.init(.notice, "Update this Mac", .trouble, "too old for \(relay)")
        } else if away.count > 1, away.count == desk.relays.count {
            self.init(.notice, "Cannot reach your relays", .trouble, "cannot reach your relays")
        } else if let relay = away.first {
            self.init(.notice, "Cannot reach \(relay.name)", .trouble, "cannot reach \(relay.name)")
        } else if !desk.polled {
            self.init(.checking, "Starting", .ready, "starting")
        } else {
            self.init(.ok, "Ready", .ready, "ready")
        }
    }

    private init(_ level: StatusMark.Level?, _ title: String, _ icon: MenuBarIcon, _ spoken: String) {
        (self.level, self.title, self.icon, self.spoken) = (level, title, icon, spoken)
    }

    /// The tooltip of the icon, and what VoiceOver says for it.
    var label: String { "Agent Sign Desk, \(spoken)" }
}

enum MenuAction: Equatable {
    case showRequest, open(DeskPlace), copy(String), updateAll, checkUpdates, settings, quit
}

/// One line of the menu, as a plain value.
enum MenuRow: Equatable {
    case separator
    case header(String)
    case item(Item)

    enum Mark: Equatable {
        case status(StatusMark.Level)
        case result(HistoryEntry.Result)
    }

    struct Item: Equatable {
        var title: String
        /// The smaller line under the title.
        var second: String?
        /// At the right edge.
        var trailing: String?
        var mark: Mark?
        var bold = false
        /// With Command.
        var key = ""
        /// nil, and no submenu: the item is gray.
        var action: MenuAction?
        var help: String?
        var submenu: [MenuRow]?
    }
}

/// The menu for a state of the desk. Only values go in and out, so a test reads it line by line.
enum DeskMenu {
    static let maxRequests = 10

    static func rows(_ desk: DeskSnapshot, now: Date, locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> [MenuRow] {
        func clock(_ d: Date) -> String { CardText.clock(d, locale: locale, timeZone: timeZone) }
        let headline = DeskHeadline(desk)
        var groups: [[MenuRow]] = [[.item(.init(title: headline.title, trailing: desk.device, mark: headline.level.map { .status($0) },
                                                bold: true, action: .open(.overview)))]]
        if desk.relays.isEmpty {
            groups.append([.item(.init(title: "Set up…", action: .open(.setup))), .item(.init(title: "Pair a relay…", action: .open(.pair)))])
        } else {
            groups.append(desk.waiting.enumerated().map { i, r in
                // Only the first one has a card, so only this one can show it.
                .item(.init(title: i == 0 ? "Show request" : "Next", second: r.act, trailing: "\(secondsLeft(r.expires, now)) s",
                            action: i == 0 ? .showRequest : .open(.overview)))
            })
            let access = openAccess(desk.access, now)
            groups.append(access.isEmpty ? [] : [.header("SSH access")] + access.map {
                .item(.init(title: "\($0.relay) can log in", trailing: "until \(clock($0.until))", action: .open(.overview)))
            })
            let yubiKey = desk.yubiKey.short
            groups.append([.header("Relays")] + desk.relays.map(relay) + [
                .header("YubiKey"), .item(.init(title: yubiKey.words, mark: .status(yubiKey.level), action: .open(.keys))),
            ])
            groups.append(update(desk, ListTime(now: now, locale: locale, timeZone: timeZone)))
            groups.append([.item(.init(title: "Keys", submenu: keys(desk.keys))),
                           .item(.init(title: "Latest requests", submenu: requests(desk.history, now: now, locale: locale, timeZone: timeZone)))])
        }
        var open: [MenuRow] = [.item(.init(title: "Open Agent Sign Desk", key: "0", action: .open(.overview))),
                               .item(.init(title: "Settings…", key: ",", action: .settings))]
        if !desk.relays.isEmpty { open.append(.item(.init(title: "Check for updates…", action: .checkUpdates))) }
        groups.append(open)
        groups.append([.item(.init(title: "Quit Agent Sign Desk", key: "q", action: .quit))])
        return Array(groups.filter { !$0.isEmpty }.joined(separator: [.separator]))
    }

    /// Whole seconds, and never more than there are.
    static func secondsLeft(_ end: Date, _ now: Date) -> Int { max(0, Int(end.timeIntervalSince(now))) }

    /// One line for each relay, with its latest end.
    private static func openAccess(_ all: [DeskSnapshot.Access], _ now: Date) -> [DeskSnapshot.Access] {
        var last: [DeskSnapshot.Access] = []
        for a in all where a.until > now {
            if let i = last.firstIndex(where: { $0.relay == a.relay }) {
                last[i].until = max(last[i].until, a.until)
            } else {
                last.append(a)
            }
        }
        return last
    }

    private static func relay(_ r: DeskSnapshot.RelayInfo) -> MenuRow {
        let level: StatusMark.Level, words: String
        switch r.reachable {
        case _ where r.unpaired: (level, words) = (.danger, "Pair again")
        case true?: (level, words) = (.ok, "Connected")
        case false?: (level, words) = (.notice, "Cannot reach")
        case nil: (level, words) = (.checking, "Checking")
        }
        return .item(.init(title: r.name, trailing: words, mark: .status(level), action: .open(.relay(r.rk))))
    }

    /// Nothing while a request waits: the request is the only thing to do.
    private static func update(_ desk: DeskSnapshot, _ time: ListTime) -> [MenuRow] {
        guard desk.waiting.isEmpty, let n = FleetText.notice(desk.fleet, time) else { return [] }
        switch n.kind {
        case .ready: return [.header(n.title), .item(.init(title: "Update everything", action: .updateAll))]
        case .running: return [.item(.init(title: n.title, second: n.second, action: .open(.updates)))]
        case .needsYou:
            return [.item(.init(title: n.title, second: n.second, mark: StatusMark.Level(n.tone).map { .status($0) }, action: .open(n.part.map { .part($0) } ?? .updates)))]
        case .left, .done: return []
        }
    }

    private static func keys(_ keys: [DeskSnapshot.KeyInfo]) -> [MenuRow] {
        let rows: [MenuRow] = keys.map { k in
            .item(.init(title: k.name, trailing: k.dead ? "No longer works" : k.source, mark: k.dead ? .status(.danger) : nil,
                        action: .copy(k.publicKey), help: "Click to copy the public key."))
        }
        return (rows.isEmpty ? [.item(.init(title: "No keys"))] : rows) + [.separator, .item(.init(title: "Manage keys…", action: .open(.keys)))]
    }

    /// Newest first. Only requests: a pairing or a new key is in the window.
    private static func requests(_ history: [HistoryEntry], now: Date, locale: Locale, timeZone: TimeZone) -> [MenuRow] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let rows: [MenuRow] = history.lazy.compactMap { e -> MenuRow? in
            guard case .request(let r) = e.content else { return nil }
            let words = CardText.history(e)
            let day = calendar.isDate(e.date, inSameDayAs: now) ? CardText.clock : CardText.date
            return .item(.init(title: words.title, second: words.second, trailing: day(e.date, locale, timeZone),
                               mark: .result(r.result), action: .open(.history)))
        }.prefix(maxRequests).map { $0 }
        return rows.isEmpty ? [.item(.init(title: "No requests yet"))] : rows
    }
}

extension DeskSnapshot.YubiKeyInfo {
    /// The state in the menu.
    var short: (level: StatusMark.Level, words: String) {
        switch count {
        case 0: return (.off, "Not plugged in")
        case 1: return (.ok, "Plugged in")
        default: return (.notice, several)
        }
    }

    private var several: String { "\(count == 2 ? "Two" : "\(count)") YubiKeys are plugged in" }

    /// The state in the settings, with the serial.
    var long: (level: StatusMark.Level, title: String, second: String) {
        switch count {
        case 0, 1: return (short.level, "YubiKey", count == 1 ? serial.map { "Plugged in, serial \($0)" } ?? short.words : short.words)
        default: return (.notice, several, "Leave only one in to make or delete keys.")
        }
    }
}
#endif
