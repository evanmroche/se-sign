#if os(macOS)
import AgentSignCore
import AppKit
import XCTest
@testable import AgentSignDeskUI

@MainActor
final class DeskMenuTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_006_060) // 09:41 UTC

    private func desk(_ change: (inout DeskSnapshot) -> Void = { _ in }) -> DeskSnapshot {
        var s = DeskSnapshot(device: "mac-desk", relays: [
            .init(name: "build-vm", url: "https://build-vm.example.com", rk: "rk1", reachable: true),
            .init(name: "lab-vm", url: "https://lab-vm.example.com", rk: "rk2", reachable: true),
        ], yubiKey: .init(count: 1), polled: true)
        change(&s)
        return s
    }

    private func request(_ act: String, _ seconds: Double) -> DeskSnapshot.Waiting {
        .init(id: act, relay: "build-vm", act: act, expires: now.addingTimeInterval(seconds))
    }

    private func rows(_ s: DeskSnapshot) -> [MenuRow] {
        DeskMenu.rows(s, now: now, locale: Locale(identifier: "en_GB"), timeZone: .gmt)
    }

    /// The menu as text: "title | second line | right edge".
    private func lines(_ rows: [MenuRow]) -> [String] {
        rows.map {
            switch $0 {
            case .separator: return "-"
            case .header(let t): return "# \(t)"
            case .item(let i): return [i.title, i.second, i.trailing].compactMap { $0 }.joined(separator: " | ")
            }
        }
    }

    private func item(_ title: String, _ rows: [MenuRow]) throws -> MenuRow.Item {
        try XCTUnwrap(rows.lazy.compactMap { if case .item(let i) = $0, i.title == title { return i } else { return nil } }.first, title)
    }

    func testReady() throws {
        let r = rows(desk())
        XCTAssertEqual(lines(r), ["Ready | mac-desk", "-", "# Relays", "build-vm | Connected", "lab-vm | Connected", "# YubiKey", "Plugged in", "-",
                                  "Keys", "Latest requests", "-", "Open Agent Sign Desk", "Settings…", "Check for updates…", "-", "Quit Agent Sign Desk"])
        XCTAssertEqual(try item("lab-vm", r).action, .open(.relay("rk2")))
        XCTAssertEqual(try ["Open Agent Sign Desk", "Settings…", "Quit Agent Sign Desk"].map { try item($0, r).key }, ["0", ",", "q"])
        XCTAssertEqual(lines(try XCTUnwrap(item("Keys", r).submenu)), ["No keys", "-", "Manage keys…"])
        let latest = try item("Latest requests", r).submenu ?? []
        XCTAssertNil(try item("No requests yet", latest).action, "nothing to click")
    }

    func testARequestComesFirstAndHidesTheUpdate() throws {
        let update: (inout DeskSnapshot) -> Void = {
            $0.fleet = FleetSnapshot(release: .available, target: .init(commit: String(repeating: "a", count: 40), release: "1.5.0"),
                                      parts: [.init(id: "desk", name: "", kind: .mac, state: .needsYou, phase: .behind)])
        }
        let idle = desk(update)
        XCTAssert(lines(rows(idle)).contains("# Update 1.5.0 is available"))
        XCTAssertEqual(try item("Update everything", rows(idle)).action, .updateAll)

        let r = rows(desk { s in
            update(&s)
            s.waiting = [self.request("Log in to web-01 as deploy", 51.9), self.request("Sign tag “v1”", -3)]
        })
        XCTAssertEqual(Array(lines(r).prefix(5)), ["2 requests wait | mac-desk", "-", "Show request | Log in to web-01 as deploy | 51 s", "Next | Sign tag “v1” | 0 s", "-"])
        XCTAssertFalse(lines(r).contains { $0.contains("Update") })
        XCTAssertEqual(try item("Show request", r).action, .showRequest)
        XCTAssertNotEqual(try item("Next", r).action, .showRequest, "it would show the other request")
    }

    func testAccessShowsTheLatestEndAndNoneThatIsOver() {
        let r = lines(rows(desk { s in
            s.access = [("a", "build-vm", 900), ("b", "build-vm", 3600), ("c", "lab-vm", -1)].map {
                .init(id: $0.0, relay: $0.1, until: self.now.addingTimeInterval($0.2))
            }
        }))
        XCTAssertEqual(r.filter { $0.contains("can log in") }, ["build-vm can log in | until 10:41"])
    }

    func testTheWordOfEachRelay() {
        let r = rows(desk { s in
            s.relays[0].reachable = false
            // An unpaired relay answers, but not to this Mac.
            s.relays[1].unpaired = true
            s.relays.append(.init(name: "mac-mini", url: "", rk: "rk3"))
            s.yubiKey.count = 0
        })
        XCTAssertEqual(Array(lines(r)[3...7]), ["build-vm | Cannot reach", "lab-vm | Pair again", "mac-mini | Checking", "# YubiKey", "Not plugged in"])
        let marks = r[3...7].compactMap { row -> MenuRow.Mark? in if case .item(let i) = row { return i.mark } else { return nil } }
        XCTAssertEqual(marks, [.status(.notice), .status(.danger), .status(.checking), .status(.off)])
    }

    func testNoRelay() {
        XCTAssertEqual(lines(rows(desk { $0.relays = [] })), ["Pair a relay to start | mac-desk", "-", "Set up…", "Pair a relay…", "-", "Open Agent Sign Desk", "Settings…", "-",
                                                              "Quit Agent Sign Desk"])
    }

    func testTheKeysSubmenuCopiesThePublicKey() throws {
        let s = desk {
            $0.keys = [.init(name: "mac-git", fingerprint: "SHA256:x", publicKey: "ecdsa AAAA", isEnclave: true),
                       .init(name: "mac-login", fingerprint: "SHA256:y", publicKey: "ecdsa BBBB", isEnclave: true, dead: true)]
        }
        let keys = try XCTUnwrap(item("Keys", rows(s)).submenu)
        XCTAssertEqual(lines(keys), ["mac-git | Touch ID", "mac-login | No longer works", "-", "Manage keys…"])
        XCTAssertEqual(try item("mac-git", keys).action, .copy("ecdsa AAAA"))
    }

    func testTheHeadlineAndItsIcon() {
        func check(_ title: String, _ icon: MenuBarIcon, _ label: String, line: UInt = #line, _ change: (inout DeskSnapshot) -> Void) {
            let h = DeskHeadline(desk(change))
            XCTAssertEqual(h.title, title, line: line)
            XCTAssertEqual(h.icon, icon, line: line)
            XCTAssertEqual(h.label, "Agent Sign Desk, " + label, line: line)
        }
        let away: (inout DeskSnapshot) -> Void = { $0.relays[0].reachable = false }
        check("Ready", .ready, "ready") { _ in }
        check("Starting", .ready, "starting") { $0.polled = false }
        check("Cannot reach build-vm", .trouble, "cannot reach build-vm", away)
        check("Cannot reach your relays", .trouble, "cannot reach your relays") { away(&$0); $0.relays[1].reachable = false }
        check("Cannot reach build-vm", .trouble, "cannot reach build-vm") { away(&$0); $0.relays.removeLast() }
        check("Pair lab-vm again", .trouble, "pair lab-vm again") { away(&$0); $0.relays[1].unpaired = true }
        // The waiting state is above every trouble.
        check("1 request waits", .waiting, "1 request waits") { away(&$0); $0.unreadableFile = "/x"; $0.waiting = [self.request("a", 9)] }
        check("Pair a relay to start", .setup, "not set up") { $0.relays = [] }
    }

    func testEachIconHasItsOwnTemplate() throws {
        let desk = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { u, _ in u.deletingLastPathComponent() }.appendingPathComponent("desk")
        var seen: Set<Data> = []
        for icon in MenuBarIcon.allCases {
            let image = try XCTUnwrap(MenuBarController.icon(icon, dir: desk))
            XCTAssertTrue(image.isTemplate)
            XCTAssertEqual(image.size, NSSize(width: 21, height: 16))
            XCTAssertEqual(image.representations.map(\.pixelsWide), [21, 42], icon.rawValue)
            seen.insert(try XCTUnwrap(image.tiffRepresentation))
        }
        XCTAssertEqual(seen.count, MenuBarIcon.allCases.count)
    }

    /// An open menu keeps its items, and so its selection, while only the time runs.
    func testTheTimeChangesInPlace() throws {
        var clicked: [MenuAction] = []
        let menu = NSMenu(), drawer = MenuDrawer { clicked.append($0) }
        let one = desk { $0.waiting = [self.request("Sign tag “v1”", 30)] }
        drawer.draw(rows(one), in: menu)
        let items = menu.items
        XCTAssertEqual(items[2].badge?.stringValue, "30 s")
        drawer.draw(DeskMenu.rows(one, now: now.addingTimeInterval(1)), in: menu)
        XCTAssertEqual(items[2].badge?.stringValue, "29 s")
        XCTAssertTrue(zip(items, menu.items).allSatisfy { $0 === $1 })
        let show = items[2]
        _ = (show.target as? NSObject)?.perform(try XCTUnwrap(show.action), with: show)
        XCTAssertEqual(clicked, [.showRequest])

        // The request ended: its place belongs to another item now, and the old item is gone.
        drawer.draw(rows(desk()), in: menu)
        XCTAssertEqual(menu.items.map(\.title).first, "Ready")
        XCTAssertFalse(menu.items.contains { $0 === items[2] })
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
