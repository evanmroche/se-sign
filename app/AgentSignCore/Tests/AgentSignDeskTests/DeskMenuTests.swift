#if os(macOS)
import AgentSignCore
import AppKit
import XCTest
@testable import AgentSignDeskUI

@MainActor
final class DeskMenuTests: XCTestCase {
    /// Version 1.5.0 is built and waits for a click.
    private static var prepared: FleetSnapshot {
        var f = FleetSnapshot(release: .available, target: .init(commit: String(repeating: "a", count: 40), release: "1.5.0"),
                              parts: [.init(id: "desk", name: "", kind: .mac, state: .needsYou, phase: .behind)], checked: true)
        f.hasPrepared = true
        return f
    }

    private let now = Date(timeIntervalSince1970: 1_800_006_060) // 09:41 UTC

    private func desk(_ change: (inout DeskSnapshot) -> Void = { _ in }) -> DeskSnapshot {
        var s = DeskSnapshot(device: "mac-desk", relays: [
            .init(name: "build-vm", url: "https://build-vm.example.com", rk: "rk1", reachable: true),
            .init(name: "lab-vm", url: "https://lab-vm.example.com", rk: "rk2", reachable: true),
        ], keys: [.init(name: "mac-git", fingerprint: "", isEnclave: true)], yubiKey: .init(count: 1), polled: true)
        change(&s)
        return s
    }

    private func request(_ act: String, _ seconds: Double) -> DeskSnapshot.Waiting {
        .init(id: act, relay: "build-vm", act: act, expires: now.addingTimeInterval(seconds))
    }

    private func rows(_ s: DeskSnapshot) -> [MenuRow] {
        DeskMenu.rows(s, now: now, locale: Locale(identifier: "en_GB"), timeZone: .gmt)
    }

    /// The menu as text: "title | second line". An item that says how things are is in brackets.
    private func lines(_ rows: [MenuRow]) -> [String] {
        rows.map {
            switch $0 {
            case .separator: return "-"
            case .item(let i):
                let text = [i.title, i.second].compactMap { $0 }.joined(separator: " | ")
                return i.isState ? "[\(text)]" : text
            }
        }
    }

    private func item(_ title: String, _ rows: [MenuRow]) throws -> MenuRow.Item {
        try XCTUnwrap(rows.lazy.compactMap { if case .item(let i) = $0, i.title == title { return i } else { return nil } }.first, title)
    }

    private let end = ["-", "Open Agent Sign Desk", "Settings…", "-", "Quit Agent Sign Desk"]

    func testWithNothingToDoItIsVeryShort() throws {
        let r = rows(desk())
        XCTAssertEqual(lines(r), ["[Ready]"] + end)
        XCTAssertEqual(try ["Open Agent Sign Desk", "Settings…", "Quit Agent Sign Desk"].map { try item($0, r).key }, ["0", ",", "q"])
        // What needs nobody adds nothing.
        XCTAssertEqual(rows(desk { s in
            s.yubiKey.count = 0
            s.access = [.init(id: "a", relay: "build-vm", until: self.now + 900)]
            s.fleet = FleetSnapshot(release: .current, version: "1.4.0")
        }), r)
    }

    func testARequestComesFirstAndHidesTheUpdate() throws {
        let update: (inout DeskSnapshot) -> Void = { $0.fleet = Self.prepared }
        XCTAssertEqual(lines(rows(desk(update))), ["[Ready]", "-", "Install update 1.5.0"] + end)
        XCTAssertEqual(try item("Install update 1.5.0", rows(desk(update))).action, .updateAll)

        let r = rows(desk { s in
            update(&s)
            s.waiting = [self.request("Log in to web-01 as deploy", 51.9), self.request("Sign tag “v1”", 60)]
        })
        // Only the first one has a card.
        XCTAssertEqual(lines(r), ["[2 requests wait]", "Show request, 51 s left | Log in to web-01 as deploy", "Then, 60 s left | Sign tag “v1”"] + end)
        XCTAssertEqual(try item("Show request, 51 s left", r).action, .showRequest)
        XCTAssertEqual(try item("Then, 60 s left", r).action, .open(.overview), "it would show the other request")
        XCTAssertTrue(lines(rows(desk { $0.waiting = [self.request("x", -3)] }))[1].hasPrefix("Show request, 0 s left"))
    }

    /// The worst trouble, and the one step for it. Each case adds a trouble that is worse.
    func testTroubleHasItsStep() throws {
        var s = desk()
        func check(_ title: String, _ button: String, _ action: MenuAction, _ level: StatusMark.Level, line: UInt = #line) throws {
            XCTAssertEqual(lines(rows(s)), ["[\(title)]", button] + end, line: line)
            XCTAssertEqual(try item(button, rows(s)).action, action, line: line)
            XCTAssertEqual(try item(title, rows(s)).mark, level, line: line)
        }
        s.relays[0].reachable = false
        try check("Cannot reach build-vm", "Try again", .tryAgain, .notice)
        s.relays[1].reachable = false
        try check("Cannot reach your relays", "Try again", .tryAgain, .notice)
        s.relays[1].unpaired = true
        try check("lab-vm no longer knows this Mac", "Pair again…", .open(.pair), .danger)
        s.keys[0].dead = true
        try check("The Mac keys no longer work", "Show keys", .open(.keys), .danger)
        s.keys = []
        try check("No keys yet", "Set up…", .open(.setup), .off)
        s.relays = []
        try check("Not set up yet", "Set up…", .open(.setup), .off)
        s.unreadableFile = "/x/relays.json"
        try check("Agent Sign cannot read its files", "Show in Finder", .showFile("/x/relays.json"), .danger)
    }

    func testTroubleStandsUnderARequest() {
        let r = lines(rows(desk { s in
            s.waiting = [self.request("Log in to web-01 as deploy", 30)]
            s.relays[0].reachable = false
        }))
        XCTAssertEqual(r, ["[1 request waits]", "Show request, 30 s left | Log in to web-01 as deploy", "-", "[Cannot reach build-vm]", "Try again"] + end)
    }

    func testTheHeadlineAndItsIcon() {
        func check(_ title: String, _ icon: MenuBarIcon, _ label: String, line: UInt = #line, _ change: (inout DeskSnapshot) -> Void) {
            let h = DeskHeadline(desk(change))
            XCTAssertEqual(h.title, title, line: line)
            XCTAssertEqual(h.icon, icon, line: line)
            XCTAssertEqual(h.label, label, line: line)
        }
        check("Ready", .ready, "Agent Sign Desk, ready") { _ in }
        // An update comes after everything that needs the owner first.
        let update: (inout DeskSnapshot) -> Void = { $0.fleet = Self.prepared }
        check("Ready", .update, "Agent Sign, update 1.5.0 is ready", update)
        check("1 request waits", .waiting, "Agent Sign Desk, 1 request waits") { update(&$0); $0.waiting = [self.request("a", 9)] }
        check("Cannot reach build-vm", .trouble, "Agent Sign Desk, cannot reach build-vm") { update(&$0); $0.relays[0].reachable = false }
        check("Not set up yet", .setup, "Agent Sign Desk, not set up yet") { update(&$0); $0.relays = [] }
        check("Agent Sign cannot read its files", .trouble, "Agent Sign Desk, Agent Sign cannot read its files") { $0.unreadableFile = "/x" }
        check("Starting", .ready, "Agent Sign Desk, starting") { $0.polled = false }
        // The waiting state is above every trouble.
        check("1 request waits", .waiting, "Agent Sign Desk, 1 request waits") { $0.unreadableFile = "/x"; $0.waiting = [self.request("a", 9)] }
        check("No keys yet", .setup, "Agent Sign Desk, no keys yet") { $0.keys = [] }
    }

    func testEachIconHasItsOwnTemplate() throws {
        let desk = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { u, _ in u.deletingLastPathComponent() }.appendingPathComponent("desk")
        var seen: Set<Data> = []
        for icon in MenuBarIcon.allCases {
            if icon == .update, !FileManager.default.fileExists(atPath: desk.appendingPathComponent("\(icon.rawValue).png").path) {
                // The picture of the ready state stands in for it.
                XCTAssertNotNil(MenuBarController.icon(icon, dir: desk))
                continue
            }
            let image = try XCTUnwrap(MenuBarController.icon(icon, dir: desk))
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size, NSSize(width: 21, height: 16))
            XCTAssertEqual(image.representations.map(\.pixelsWide), [21, 42], icon.rawValue)
            seen.insert(try XCTUnwrap(image.tiffRepresentation))
        }
        XCTAssertGreaterThanOrEqual(seen.count, MenuBarIcon.allCases.count - 1)
    }

    /// An open menu keeps its items, and so its selection, while only the time runs.
    func testTheTimeChangesInPlace() throws {
        var clicked: [MenuAction] = []
        let menu = NSMenu(), drawer = MenuDrawer { clicked.append($0) }
        let one = desk { $0.waiting = [self.request("Sign tag “v1”", 30)] }
        drawer.draw(rows(one), in: menu)
        let items = menu.items
        XCTAssertTrue(items[1].title.hasPrefix("Show request, 30 s left"))
        drawer.draw(DeskMenu.rows(one, now: now.addingTimeInterval(1)), in: menu)
        XCTAssertTrue(items[1].title.hasPrefix("Show request, 29 s left"))
        XCTAssertTrue(zip(items, menu.items).allSatisfy { $0 === $1 })
        let show = items[1]
        _ = (show.target as? NSObject)?.perform(try XCTUnwrap(show.action), with: show)
        XCTAssertEqual(clicked, [.showRequest])

        // The request ended: its place belongs to another item now, and the old item is gone.
        drawer.draw(rows(desk()), in: menu)
        XCTAssertEqual(menu.items.first?.title.hasSuffix("Ready"), true)
        XCTAssertFalse(menu.items.contains { $0 === items[1] })
    }
}

@MainActor
final class DeskSettingsTests: XCTestCase {
    func testTheWordsForTheYubiKey() {
        func words(_ y: DeskSnapshot.YubiKeyInfo) -> [String] { [y.long.title, y.long.second] }
        XCTAssertEqual(words(.init(count: 1, serial: "123")), ["YubiKey", "Plugged in, serial 123"])
        XCTAssertEqual(words(.init(count: 1)), ["YubiKey", "Plugged in"])
        XCTAssertEqual(words(.init()), ["YubiKey", "Not plugged in"])
        XCTAssertEqual(words(.init(count: 2, serial: "123")), ["Two YubiKeys are plugged in", "Leave only one in to make or delete keys."])
        // The switch that allows a delete is off with its reason.
        let why = [DeskSnapshot.YubiKeyInfo(), .init(count: 2), .init(count: 1, hasYkman: false), .init(count: 1, hasYkman: true)].map(\.noDelete)
        XCTAssertEqual(why, ["Plug in the YubiKey first.", "Leave only one YubiKey in first.", "Install ykman first.", nil])
    }

    func testReturnNeverQuitsWhileARequestWaits() {
        let a = DeskQuit.alert()
        XCTAssertEqual(a.buttons.map(\.title), ["Cancel", "Quit"])
        XCTAssertEqual(a.buttons.first?.keyEquivalent, "\r")
    }

    func testTheShortcutFollowsTheSettingAndTriesAgain() throws {
        let suite = "agent-sign-shortcut-test"
        let d = try XCTUnwrap(UserDefaults(suiteName: suite))
        d.removePersistentDomain(forName: suite)
        defer { d.removePersistentDomain(forName: suite) }
        var free = false, listening = false, shown = 0
        var press: (@MainActor () -> Void)?
        let s = RequestShortcut(defaults: d, listen: { pressed in
            guard free else { return nil }
            (listening, press) = (true, pressed)
            return { listening = false }
        }, pressed: { shown += 1 })
        XCTAssertFalse(s.taken, "off is not a problem")

        d.set(true, forKey: DeskSettings.shortcutKey)
        s.apply()
        XCTAssertTrue(s.taken)
        free = true
        s.apply()
        XCTAssertFalse(s.taken)
        XCTAssertTrue(listening)
        press?()
        XCTAssertEqual(shown, 1)

        d.set(false, forKey: DeskSettings.shortcutKey)
        s.apply()
        XCTAssertFalse(listening)
    }

    func testTheWindowKeepsItsTopWhenThePageChanges() throws {
        let saved = UserDefaults.standard.object(forKey: "settingsTab"), delete = UserDefaults.standard.object(forKey: DeskSettings.allowYubiKeyDeleteKey)
        defer {
            UserDefaults.standard.set(saved, forKey: "settingsTab")
            UserDefaults.standard.set(delete, forKey: DeskSettings.allowYubiKeyDeleteKey)
        }
        UserDefaults.standard.set("general", forKey: "settingsTab")
        let d = try XCTUnwrap(UserDefaults(suiteName: "agent-sign-shortcut-test"))
        let c = SettingsWindowController(model: DeskModel(), shortcut: RequestShortcut(defaults: d, listen: { _ in nil }, pressed: {}), open: { _ in })
        c.prepare()
        let w = try XCTUnwrap(c.window), before = w.frame
        XCTAssertEqual(w.contentLayoutRect.width, 520)
        c.select(.yubiKey)
        XCTAssertLessThan(w.frame.height, before.height)
        XCTAssertEqual(w.frame.maxY, before.maxY)
        XCTAssertEqual(UserDefaults.standard.string(forKey: "settingsTab"), "yubiKey", "it opens on this page next time")

        // Deletes from the YubiKey do not stay allowed behind a closed window.
        UserDefaults.standard.set(true, forKey: DeskSettings.allowYubiKeyDeleteKey)
        w.close()
        XCTAssertFalse(UserDefaults.standard.bool(forKey: DeskSettings.allowYubiKeyDeleteKey))
    }
}
#endif
