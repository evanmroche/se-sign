#if os(macOS) && DEBUG
import AgentSignCore
import AppKit
import XCTest
@testable import AgentSignDeskUI
@testable import agent_sign_desk

@MainActor
final class DeskWindowTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_006_060) // 15 January 2027, 09:41 UTC
    private var time: ListTime { ListTime(now: now, locale: Locale(identifier: "en_GB"), timeZone: .gmt) }

    private func desk(_ change: (inout DeskSnapshot) -> Void = { _ in }) -> DeskSnapshot {
        var s = DeskSnapshot(device: "mac-desk", relays: [
            .init(name: "build-vm", url: "https://build-vm.example.com", rk: "rk1", reachable: true),
            .init(name: "lab-vm", url: "https://lab-vm.example.com", rk: "rk2", reachable: true),
        ], keys: [.init(name: "mac-git", fingerprint: "", isEnclave: true)], polled: true)
        change(&s)
        return s
    }

    private func status(_ change: (inout DeskSnapshot) -> Void = { _ in }) -> DeskStatus { DeskStatus(desk(change), time: time) }

    // MARK: The status

    func testTheWorstTroubleComesFirst() {
        // Each step adds a trouble that is worse than the ones before.
        var s = desk { $0.polled = false }
        func title() -> String { DeskStatus(s, time: time).title }
        XCTAssertEqual(title(), "Starting")
        s.polled = true
        XCTAssertEqual(title(), "Ready")
        s.waiting = [.init(id: "a", relay: "build-vm", act: "x", expires: now)]
        XCTAssertEqual(title(), "1 request waits")
        s.waiting.append(.init(id: "b", relay: "build-vm", act: "x", expires: now))
        XCTAssertEqual(title(), "2 requests wait")
        s.relays[0].reachable = false
        XCTAssertEqual(title(), "Cannot reach build-vm")
        s.relays[1].reachable = false
        XCTAssertEqual(title(), "Cannot reach your relays")
        s.relays[1].unpaired = true
        XCTAssertEqual(title(), "Pair lab-vm again")
        s.keys = [.init(name: "mac-git", fingerprint: "", isEnclave: true, dead: true)]
        XCTAssertEqual(title(), "The Mac keys no longer work")
        s.unreadableFile = "/tmp/desk/keys.json"
        XCTAssertEqual(title(), "Agent Sign cannot read its files")
        XCTAssertEqual(DeskStatus(s, time: time).text, "/tmp/desk/keys.json. Nothing was changed.")
    }

    // MARK: The setup

    func testTheSetupGoesOnStepAtATime() {
        func p(_ keys: Bool, _ relay: Bool, _ tried: Bool, _ asked: Bool = false, _ skipped: Set<SetupProgress.Step> = []) -> SetupProgress {
            SetupProgress(hasKeys: keys, hasRelay: relay, tried: tried, wasAsked: asked, skipped: skipped)
        }
        func states(_ p: SetupProgress) -> [SetupProgress.State?] { SetupProgress.Step.allCases.map { p.states[$0] } }
        XCTAssertEqual(states(p(false, false, false)), [.now, .later, .later, .later])
        XCTAssertEqual(states(p(true, false, false)), [.done, .now, .later, .later])
        XCTAssertEqual(states(p(true, true, false)), [.done, .done, .now, .later])
        XCTAssertEqual(p(true, true, true).current, .agent, "no request comes before the agent uses the relay")
        XCTAssertEqual(p(true, true, true, true).current, nil)
        XCTAssertTrue(p(true, true, false, false, [.sample]).isReady, "the sample is only a look")
        XCTAssertEqual(states(p(false, false, false, false, [.keys])), [.skipped, .now, .later, .later])
        let left = p(false, false, false, false, [.keys, .relay, .sample, .agent])
        XCTAssertNil(left.current)
        XCTAssertFalse(left.isReady)
        XCTAssertEqual(states(p(true, false, false, false, [.keys])), [.done, .now, .later, .later], "a key that came later counts")
    }

    func testARequestShowsThatTheAgentIsConnected() {
        XCTAssertFalse(DeskSnapshot(history: [.init(date: Date(), .event(.paired, "build-vm"))]).wasAsked)
        XCTAssertTrue(DeskSnapshot(history: [.sample(1, "Log in", .expired)]).wasAsked)
        XCTAssertTrue(DeskSnapshot(waiting: [.init(id: "1", relay: "build-vm", act: "x", expires: Date())]).wasAsked)
    }

    func testTheFirstStepOffersOnlyWhatWorks() {
        typealias YK = DeskSnapshot.YubiKeyInfo
        func acts(_ yk: YK, _ trouble: DeskSnapshot.MacKeyTrouble? = nil) -> [SetupKeys.Act] {
            SetupKeys(DeskSnapshot(yubiKey: yk, macKeyTrouble: trouble)).acts
        }
        XCTAssertEqual(acts(YK()), [.makeMac])
        XCTAssertEqual(acts(YK(count: 1, loaded: ["yk-git"], hasYkman: true)), [.makeMac, .add(["yk-git"])])
        XCTAssertEqual(acts(YK(count: 1, hasYkman: true)), [.makeMac, .load], "it can have keys")
        XCTAssertEqual(acts(YK(count: 1, hasYkman: true, used: [])), [.makeMac, .makeYubiKey("yk-login")])
        XCTAssertEqual(acts(YK(count: 2)), [.makeMac])
        let why = DeskSnapshot.MacKeyTrouble.touchID("Open the lid.")
        XCTAssertEqual(acts(YK(), why), [.tryAgain, .password])
        XCTAssertEqual(acts(YK(count: 1, loaded: ["yk-git"]), why).first, .add(["yk-git"]), "it works now")
        // Every variant has a main button.
        for yk in [YK(), YK(count: 1), YK(count: 2), YK(count: 1, loaded: ["yk-ca"], hasYkman: false)] {
            for t in [nil, why, .noEnclave, .other("x")] as [DeskSnapshot.MacKeyTrouble?] { XCTAssertFalse(acts(yk, t).isEmpty, "\(yk) \(String(describing: t))") }
        }
        XCTAssertEqual(SetupKeys(DeskSnapshot(yubiKey: YK(count: 1, loaded: ["yk-ca"], hasYkman: false), macKeyTrouble: .noEnclave)).command, "brew install ykman")
    }

    func testAnEmptyYubiKeySaysItBeforeTheClick() {
        let empty = SetupKeys(DeskSnapshot(yubiKey: .init(count: 1, hasYkman: true, used: [])))
        XCTAssertEqual(empty.text, "This YubiKey is empty. Its first key needs one command in Terminal.")
        XCTAssertNil(SetupKeys(DeskSnapshot(yubiKey: .init(count: 1, hasYkman: true, used: ["yk-git"]))).text)
    }

    /// The same page as on the iPhone, with the words of a Mac.
    func testTheStepsForAServer() {
        let mac = ServerSetup(words: .mac).page(.relay), phone = ServerSetup().page(.relay)
        XCTAssertEqual(mac.steps.map(\.title), phone.steps.map(\.title))
        XCTAssertEqual(mac.steps.map { $0.commands.map(\.line) }, phone.steps.map { $0.commands.map(\.line) })
        XCTAssertFalse("\(ServerSetup(words: .mac).pages)".contains("this iPhone"))
        XCTAssertFalse("\(mac)".contains("scan"), "a Mac has no camera for it")
    }

    /// AppKit gives a new window's keyboard to its first control, and the page scrolls to it.
    func testAPageOpensAtItsTop() async throws {
        _ = NSApplication.shared
        let entries = (0..<9).map { HistoryEntry.sample(Double($0), "Log in to web-\($0) as deploy", .denied) }
        let c = DeskWindowController(model: DeskModel(desk { s in
            s.history = entries
            s.waiting = (0..<3).map { .init(id: "\($0)", relay: "build-vm", act: "x", expires: Date() + 60) }
        }))
        c.prepare()
        let w = try XCTUnwrap(c.window)
        w.setContentSize(NSSize(width: 680, height: 440))
        w.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        w.makeKeyAndOrderFront(nil)
        defer { w.orderOut(nil) }
        try await Task.sleep(nanoseconds: 500_000_000)
        try atTop(w)
        // The same page in the window of the pictures, which gets its size in other steps.
        for s in SampleRegistry.all where ["desk.waiting", "desk.keys", "desk.relay.trouble", "update.extremes"].contains(s.id) {
            let shot = WindowShot(s, dark: false, contrast: false)
            _ = await shot.picture()
            try atTop(shot.window, s.id, scrolls: s.id == "desk.waiting")
            shot.close()
        }
    }

    private func atTop(_ w: NSWindow, _ id: String = "", scrolls: Bool = true) throws {
        func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
        // The sidebar is a table.
        let pages = all(try XCTUnwrap(w.contentView)).compactMap { $0 as? NSScrollView }.filter { !($0.documentView is NSTableView) }
        let page = try XCTUnwrap(pages.first), content = try XCTUnwrap(page.documentView)
        if scrolls { XCTAssertGreaterThan(content.frame.height, page.contentView.bounds.height, "or there is nothing to scroll") }
        XCTAssertEqual(page.contentView.bounds.minY, 0, id)
    }

    func testASkippedSetupCanOpenAgain() {
        XCTAssertEqual(status { $0.relays = [] }.step, .setUp)
        XCTAssertEqual(status { $0.keys = [] }.step, .setUp)
        let keys = [DeskSettings.setupKey] + SetupProgress.Step.allCases.map(DeskSettings.setupSkipKey), old = keys.map(UserDefaults.standard.object)
        defer { for (k, v) in zip(keys, old) { UserDefaults.standard.set(v, forKey: k) } }
        UserDefaults.standard.set(false, forKey: DeskSettings.setupKey)
        UserDefaults.standard.set(true, forKey: DeskSettings.setupSkipKey(.relay))
        let n = DeskNavigation(.keys)
        n.go(.setup)
        XCTAssertEqual(n.tab, .overview)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: DeskSettings.setupKey))
        XCTAssertFalse(UserDefaults.standard.bool(forKey: DeskSettings.setupSkipKey(.relay)))
    }

    func testTheLineUnderTheStatus() {
        let yk = DeskSnapshot.KeyInfo(name: "yk-git", fingerprint: "", isEnclave: false)
        XCTAssertEqual(status().lines, [], "nothing is missing")
        XCTAssertEqual(status { $0.keys = [yk]; $0.yubiKey.count = 1 }.lines, [])
        XCTAssertEqual(status { $0.keys = [yk] }.lines, ["YubiKey not plugged in"])
        XCTAssertEqual(status { $0.relays[0].reachable = false }.lines, ["1 of 2 relays connected"])
        XCTAssertEqual(status { $0.relays[0].reachable = false; $0.relays.removeLast() }.lines, [], "the title says it")
        XCTAssertEqual(status { $0.polled = false; $0.keys = [yk] }.lines, [], "nothing is known yet")
    }

    func testTheLastAnswer() {
        func text(_ last: Date?) -> String? { status { $0.relays[0].reachable = false; $0.relays[0].lastAnswer = last }.text }
        XCTAssertEqual(text(now - 29 * 60), "Last answer 09:12. Is Tailscale or the VPN on? Is build-vm awake?")
        XCTAssertEqual(text(now - 86_400), "Last answer yesterday, 09:41. Is Tailscale or the VPN on? Is build-vm awake?")
        XCTAssertEqual(text(now - 3 * 86_400), "Last answer 12 Jan 2027, 09:41. Is Tailscale or the VPN on? Is build-vm awake?")
        XCTAssertEqual(text(nil), "Is Tailscale or the VPN on? Is build-vm awake?")
    }

    // MARK: Going to a place

    func testEveryPlaceOpensItsPage() {
        let n = DeskNavigation(), id = UUID()
        let tabs: [(DeskPlace, DeskTab)] = [(.history, .history), (.keys, .keys), (.hosts, .hosts), (.updates, .updates), (.relays, .relays), (.overview, .overview)]
        for (place, tab) in tabs {
            n.go(place)
            XCTAssertEqual(n.tab, tab)
        }
        XCTAssertEqual(n.open, [])
        n.go(.relay("rk2"))
        XCTAssertEqual(n.tab, .relays)
        XCTAssertEqual(n.open, [DeskNavigation.relayRow("rk2")])
        XCTAssertFalse(n.wantsPairing)
        n.go(.entry(id))
        XCTAssertEqual(n.tab, .history)
        XCTAssertTrue(n.open.contains(DeskNavigation.historyRow(id)))
        n.go(.pair)
        XCTAssertEqual(n.tab, .relays)
        XCTAssertTrue(n.wantsPairing)
    }

    func testTheCounts() {
        let s = desk { s in
            s.hosts = [.init(fingerprint: "a", name: "web"), .init(fingerprint: "b", name: "web"), .init(fingerprint: "c", name: "db")]
            s.fleet.parts = [PartSnapshot(id: "1", name: "a", kind: .relay, state: .current, phase: .current)]
        }
        XCTAssertEqual(DeskTab.allCases.map { $0.count(s) }, [nil, nil, 2, 1, 2, nil], "one host can have two keys")
        XCTAssertNil(DeskTab.relays.count(desk { $0.relays = []; $0.unreadableFile = "/x/relays.json" }), "0 would say that they are gone")
        XCTAssertEqual(DeskTab.keys.count(desk { $0.unreadableFile = "/x/relays.json" }), 1)
        XCTAssertEqual(DeskTab.updates.count(desk { $0.fleet.parts = [PartSnapshot(id: "1", name: "a", kind: .relay, state: .needsYou, phase: .off)] }), 1)
    }

    /// Command with a number, in the real window, off the screen.
    func testTheNumberKeys() async throws {
        _ = NSApplication.shared
        let c = DeskWindowController(model: DeskModel(desk()))
        c.prepare()
        let w = try XCTUnwrap(c.window)
        w.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        w.orderFrontRegardless()
        defer { w.orderOut(nil) }
        try await Task.sleep(nanoseconds: 300_000_000)
        // The place of an earlier run can come back, so only the smallest size is fixed.
        XCTAssertEqual(w.contentMinSize.width, 680)
        // The title bar has another height on each macOS.
        XCTAssertEqual(w.contentMinSize.height, 440, accuracy: 6)
        func press(_ key: String) -> Bool {
            w.performKeyEquivalent(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: w.windowNumber,
                                                          context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!)
        }
        for (i, tab) in DeskTab.allCases.enumerated().reversed() {
            XCTAssertTrue(press("\(i + 1)"), "\(tab)")
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertEqual(c.navigation.tab, tab)
        }
        XCTAssertFalse(press("f"), "no search")
    }

    /// Tab goes from the sidebar to the first row. The arrows go on, and Space and Return open a row.
    func testTheKeysInAList() async throws {
        _ = NSApplication.shared
        let entries = (0..<3).map { HistoryEntry.sample(Double($0), "Log in to web-\($0) as deploy", .denied) }
        let c = DeskWindowController(model: DeskModel(desk { $0.history = entries }))
        c.prepare()
        c.navigation.go(.history)
        let w = try XCTUnwrap(c.window)
        w.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        w.makeKeyAndOrderFront(nil)
        defer { w.orderOut(nil) }
        try await Task.sleep(nanoseconds: 400_000_000)
        func press(_ key: String, _ code: UInt16) async throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                w.sendEvent(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil,
                                             characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!)
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        let rows = entries.map { DeskNavigation.historyRow($0.id) }, down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        var tabs = 0
        while c.navigation.open.isEmpty, tabs < 4 {
            try await press("\t", 48)
            try await press(" ", 49)
            tabs += 1
        }
        XCTAssertEqual(c.navigation.open, [rows[0]], "the first row, after \(tabs) tabs")
        try await press(down, 125)
        try await press("\r", 36)
        XCTAssertEqual(c.navigation.open, [rows[0], rows[1]])
        try await press(" ", 49)
        XCTAssertEqual(c.navigation.open, [rows[0]], "it closes again")
    }

    /// Return updates everything, but on a row it only opens the row.
    func testReturnOnThePageOfTheUpdates() async throws {
        _ = NSApplication.shared
        var updates = 0, actions = DeskActions()
        actions.updateAll = { updates += 1 }
        let c = DeskWindowController(model: DeskModel(desk { $0.fleet = .sample(behind: true, automatic: false) }, actions: actions))
        c.prepare()
        c.navigation.go(.updates)
        let w = try XCTUnwrap(c.window)
        w.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        w.makeKeyAndOrderFront(nil)
        defer { w.orderOut(nil) }
        try await Task.sleep(nanoseconds: 400_000_000)
        func press(_ key: String, _ code: UInt16) async throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                w.sendEvent(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber, context: nil,
                                             characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!)
            }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        try await press("\r", 36)
        XCTAssertEqual(updates, 1)
        for _ in 0..<4 where c.navigation.open.isEmpty {
            try await press("\t", 48)
            try await press(" ", 49)
        }
        XCTAssertEqual(c.navigation.open, [DeskNavigation.partRow("rk1")])
        let before = updates
        try await press("\r", 36)
        XCTAssertEqual(c.navigation.open, [], "it closes the row")
        XCTAssertEqual(updates, before)
    }

    // MARK: The times and the days

    func testTheTimeLeft() {
        func left(_ s: TimeInterval) -> String { time.left(until: now + s) }
        XCTAssertEqual(([899, 60, 5, 3600, 14399, 28800] as [TimeInterval]).map(left), ["14 min", "1 min", "1 min", "1 h", "3 h 59 min", "8 h"])
    }

    func testTheDaysOfTheHistory() {
        func entry(_ hours: Double) -> HistoryEntry { HistoryEntry(date: now - hours * 3600, .event(.trusted, "\(hours)")) }
        let days = time.days([entry(0), entry(9), entry(10), entry(33), entry(34), entry(80)])
        XCTAssertEqual(days.map(\.name), ["Today", "Yesterday", "13 Jan 2027", "12 Jan 2027"])
        XCTAssertEqual(days.map(\.entries.count), [2, 2, 1, 1], "midnight is 9 h 41 min ago")
        XCTAssertEqual(time.short(now - 33 * 3600), "Yesterday")
        XCTAssertEqual(time.days([]).count, 0)
    }

    func testARefusalSaysWhyInItsRow() {
        let refused = HistoryEntry.sample(1, "Git commit", .refused, reason: "Refused: the message does not match", kind: .commit)
        XCTAssertEqual(CardText.historyRow(refused).second, "Refused: the message does not match, build-vm")
        // Another reason can be a raw text, so it stands only in the open row.
        let failed = HistoryEntry.sample(1, "Git commit", .failed, reason: "agent refused operation", kind: .commit)
        XCTAssertEqual(CardText.historyRow(failed).second, "Failed, build-vm")
        XCTAssertEqual(CardText.historyRow(.sample(1, "x", .approved, key: "yk-git"), withKey: true).second, "Approved with yk-git, build-vm")
    }

    // MARK: The keys of this Mac

    func testTheKeysOfTheFirstStart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DeskStore(dir: dir), state = DeskState(store: store)
        var trouble: DeskSnapshot.MacKeyTrouble? = .noEnclave, asked: [Bool] = []
        state.macKeyTrouble = { trouble }
        state.makeEnclaveKey = { name, allowPassword in
            asked.append(allowPassword)
            return .init(name: name, line: "line-\(name)", source: .enclave, protection: allowPassword ? .password : .touchID)
        }
        // Nothing is made before the owner asks.
        XCTAssertTrue(state.isNew)
        state.record(reachable: [:])
        XCTAssertEqual(state.model.snapshot.macKeyTrouble, .noEnclave, "the setup knows it before a click")
        let link = try PairingLink("agentsign://pair?v=1&name=vm&url=https://vm.test&key=\(Data(repeating: 7, count: 32).base64URL)&code=\(Data(repeating: 1, count: 16).base64URL)")
        let refused = await state.model.actions.pair(link, "mac-desk")
        guard case .failure(let e) = refused else { return XCTFail("paired with no key") }
        XCTAssertEqual(e.trouble, .noKeys)
        XCTAssertEqual(asked, [])
        await state.makeMacKeys(allowPassword: true)
        XCTAssertEqual(state.model.snapshot.macKeyTrouble, .noEnclave)
        trouble = .touchID("Open the lid.")
        await state.makeMacKeys(allowPassword: false)
        XCTAssertEqual(state.model.snapshot.macKeyTrouble, trouble)
        XCTAssertEqual(asked, [], "only the owner allows the password")
        XCTAssertEqual(store.keys, [])

        await state.makeMacKeys(allowPassword: true)
        XCTAssertNil(state.model.snapshot.macKeyTrouble)
        XCTAssertEqual(asked, [true, true])
        XCTAssertFalse(state.isNew)
        XCTAssertEqual(Set(store.keys.map(\.name)), ["mac-login", "mac-git"])
        trouble = nil
        await state.makeMacKeys(allowPassword: false)
        XCTAssertEqual(asked.count, 2, "both keys are there")
    }
}
#endif
