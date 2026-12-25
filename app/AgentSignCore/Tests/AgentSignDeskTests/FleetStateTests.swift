#if os(macOS)
import Foundation
import XCTest
@testable import AgentSignCore
@testable import agent_sign_desk

private let c0 = String(repeating: "a", count: 40), c1 = String(repeating: "b", count: 40), c2 = String(repeating: "c", count: 40)
private let c3 = String(repeating: "d", count: 40)
private let releases = [c0: "1.4.0", c1: "1.5.0", c2: "1.6.0", c3: "1.7.0"]

/// Relays, a Mac, and an iPhone that behave like the real ones, with a clock that the test moves.
@MainActor
private final class World {
    final class Relay {
        var commit = c0, mode = "on", state = "idle", target = "", error = "", checked = 1
        /// proxy: `tailscale serve` answers for a relay that does not run.
        var proxy = false, pending = 0
        var up = true, linux = true, asks = 0
        /// The updater ends at this time, and `result` says how.
        var ends: Date?
        var result = "ok"
    }

    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var newest = c1
    var relays: [String: Relay] = ["vm": Relay(), "vm2": Relay()]
    var desk = c0, phone = c0, phoneSeen = 1
    var phoneThere = true
    /// Another device with the app: its commit, and when it called.
    var pad: (commit: String, seen: Int)?
    /// An approval card is open on the desk.
    var card = false
    /// The install script of the relay on this Mac. It goes on when the desk stops.
    var script: (relay: Relay, commit: String, ends: Date)?
    /// Actions that take time.
    var asleep: [(ends: Date, by: Worker, wake: CheckedContinuation<Void, Never>)] = []
    var disk: Data?
    /// What Apple has: the hash of each build number. And what it says about the newest one.
    var apple: [String: String] = [:], uploads = 0
    var answer = FleetPlan.Outcome.inTestFlight(nil)
    /// The app on the iPhone, when it says more than its commit.
    var app: (channel: String, build: String, ends: Int)?
    var log: [String] = []

    /// Time passes: the updaters of the relays end.
    func pass(_ s: TimeInterval) {
        now += s
        for r in relays.values { finish(r) }
        if let s = script, now >= s.ends { (s.relay.commit, script) = (s.commit, nil) }
        let due = asleep.filter { now >= $0.ends }
        asleep.removeAll { now >= $0.ends }
        for a in due {
            a.by.asleep -= 1
            a.wake.resume()
        }
    }

    private func finish(_ r: Relay) {
        guard let e = r.ends, now >= e else { return }
        (r.ends, r.checked) = (nil, r.checked + 1)
        if r.result == "ok" { (r.commit, r.state, r.target, r.error) = (newest, "idle", "", "") } else { (r.state, r.target, r.error) = ("failed", newest, r.result) }
    }
}

/// One desk process in that world.
@MainActor
private final class Worker: FleetWorker {
    let w: World
    var automatic = true
    var target: FleetPlan.Target?
    var problem: String?
    var trouble: FleetPlan.Trouble? { problem == nil ? nil : .checkFailed }
    var asked: [FleetPlan.Request] = []
    var actions: [FleetPlan.Action] = []
    var saves = 0, statusCalls: [String: Int] = [:]
    var running: String
    var deskCrashes = false
    /// Replaces the result of an action.
    var result: ((FleetPlan.Action) -> FleetPlan.Outcome?) = { _ in nil }
    /// The process is dead: nothing it does counts.
    var dead = false
    /// The number of actions that wait for the clock.
    var asleep = 0
    var checked = true
    var checksByItself = true
    /// How long the owner takes for Touch ID, and a disk that takes no more files.
    var prompt: TimeInterval = 0, full = false
    var delivery = PhoneDelivery()
    func signingEnds() async -> Date? { nil }

    init(_ w: World) {
        self.w = w
        running = w.desk
        look()
    }

    private func look() { target = .init(commit: w.newest, release: releases[w.newest]!) }
    var now: Date { w.now }
    func relays() -> [FleetPlan.Paired] { w.relays.keys.sorted().map { .init(id: "rk-\($0)", name: $0, local: !w.relays[$0]!.linux) } }
    private func relay(_ id: String) -> World.Relay { w.relays[String(id.dropFirst(3))]! }

    func status(_ id: String) async throws -> RelayStatus {
        statusCalls[id, default: 0] += 1
        let r = relay(id)
        if r.proxy {
            var e = RelayError("the server answered without a valid relay signature (HTTP 502)")
            e.unsigned = true
            throw e
        }
        guard r.up else {
            var e = RelayError("no answer")
            e.unreachable = true
            throw e
        }
        var devices: [[String: Any]] = [["device": "iPhone", "version": "\(releases[w.phone]!)+\(w.phone)", "seen": w.phoneSeen], ["device": "mac-desk", "version": "", "seen": 0]]
        if let a = w.app { devices[0].merge(["channel": a.channel, "build": a.build, "ends": a.ends]) { $1 } }
        if let p = w.pad { devices.append(["device": "iPad", "version": "\(releases[p.commit]!)+\(p.commit)", "seen": p.seen]) }
        let d: [String: Any] = ["version": releases[r.commit]!, "commit": r.commit, "os": r.linux ? "linux" : "darwin", "started": 1, "protocol": 1, "extra": true,
                                "update": ["mode": r.linux ? r.mode : "local", "state": r.state, "target": r.target, "error": r.error, "checked": r.checked],
                                "devices": devices, "pending": r.pending]
        return try JSONDecoder().decode(RelayStatus.self, from: JSONSerialization.data(withJSONObject: d))
    }

    func deskVersion() async -> String { "\(releases[running]!)+\(running)" }
    func crashed(_ t: FleetPlan.Target) -> Bool { deskCrashes }
    /// The clone has what the last check of this desk brought.
    func standing(_ k: FleetPlan.Kind, commit: String, _ t: FleetPlan.Target) async -> FleetPlan.Standing {
        commit > max(t.commit, target?.commit ?? "") ? .unknown : commit < t.commit ? .behind : .current
    }
    var checks = 0
    func check() async {
        checks += 1
        if problem == nil { look() }
    }
    func requests() -> [FleetPlan.Request] {
        defer { asked = [] }
        return asked
    }
    func load() -> FleetPlan.Rollout? { w.disk.map { try! JSONDecoder().decode(FleetPlan.Rollout.self, from: $0) } }
    func save(_ r: FleetPlan.Rollout) -> Bool {
        guard !dead, !full else { return false }
        saves += 1
        w.disk = try! JSONEncoder().encode(r)
        return true
    }
    func log(_ line: String) { w.log.append(line) }

    func run(_ a: FleetPlan.Action, _ t: FleetPlan.Target, began: @escaping @MainActor (FleetPlan.Reason) -> Bool) async -> FleetPlan.Outcome {
        guard !dead else { return .waiting("dead") }
        actions.append(a)
        if let o = result(a) { return o }
        switch a {
        case .ask(let id):
            let r = relay(id)
            r.asks += 1
            if r.ends == nil { (r.state, r.ends) = ("building", w.now + 120) }
        case .installMacRelay(let id):
            if w.script != nil { return .waiting("earlier script") }
            _ = began(.checking)
            await sleep(60)
            if w.card { return .waiting("card") }
            w.script = (relay(id), t.commit, w.now + 60)
            await sleep(60)
        case .installDesk:
            _ = began(.unpacking)
            await sleep(90)
            if w.card { return .waiting("card") }
            if !dead { w.desk = t.commit }
        case .buildPhone:
            _ = began(.building)
            await sleep(120)
            return .built(.init(commit: t.commit, path: "/kept.app", profileMade: w.now, profileEnds: w.now + 365 * 86400))
        case .installPhone:
            guard w.phoneThere else { return .waiting(FleetPlan.phoneAway, .away) }
            _ = began(.installing)
            await sleep(20)
            if w.card { return .waiting("card") }
            if let why = FleetPlan.phoneHold(w.relays.filter { $0.value.up }.map { ($0.key, $0.value.pending) }) { return .waiting(why) }
            // The relays hear of it only when the app calls them.
            if !dead { w.phone = t.commit }
        case .archivePhone:
            _ = began(.archiving)
            await sleep(120)
            let number = PhoneDelivery.number(commits: ["a": 1, "b": 2, "c": 3][t.commit.prefix(1)]!, after: load()?.parts.first { $0.kind == .phone }?.number)
            return .built(.init(commit: t.commit, path: "", release: t.release, ipa: "/kept.ipa", number: number, sha256: "hash \(number)", built: w.now))
        case .uploadPhone(let b):
            if let why = FleetPlan.phoneHold(w.relays.map { ($0.key, $0.value.pending) }) { return .waiting(why) }
            await sleep(prompt)
            guard began(.sending) else { return .needsYou("Nothing was sent", next: "x", .failed) }
            w.uploads += 1
            if w.apple[b.number!] != nil { return .taken }
            w.apple[b.number!] = b.sha256!
            await sleep(30)
            return .sent(nil)
        case .askApple: return w.answer
        }
        return .done
    }

    private func sleep(_ s: TimeInterval) async {
        if s == 0 { return }
        asleep += 1
        await withCheckedContinuation { w.asleep.append((w.now + s, self, $0)) }
    }
}

/// Whole updates of a system, with fakes for every side effect.
@MainActor
final class FleetStateTests: XCTestCase {
    private var w: World!
    private var d: Worker!
    private var f: FleetState!

    private func boot(automatic: Bool = true) {
        d?.dead = true
        d = Worker(w)
        d.automatic = automatic
        f = FleetState(worker: d)
    }

    private func begin(automatic: Bool = true) {
        (w, d, f) = (World(), nil, nil)
        boot(automatic: automatic)
    }

    /// Ticks each 5 s. A desk that installed itself starts again, as launchd does it.
    private func run(_ seconds: TimeInterval, until done: () -> Bool = { false }) async {
        let end = w.now + seconds
        while w.now < end, !done() {
            w.pass(5)
            await f.tick()
            let d = self.d!
            await f.settle { d.asleep }
            if d.running != w.desk { boot(automatic: d.automatic) }
        }
    }

    private func part(_ id: String) -> FleetPlan.Part { f.parts.first { $0.id == id }! }
    private func state(_ id: String) -> FleetPlan.State { part(id).state }
    private var allDone: Bool { f.overall.hasPrefix("Everything is up to date (\(releases[w.newest]!))") }
    private var deskAndPhone: [String] { [w.desk, w.phone] }

    func testWholeUpdate() async {
        begin()
        await run(3600) { allDone }
        XCTAssertEqual(f.overall, "Everything is up to date (1.5.0)")
        XCTAssertEqual(w.relays.values.map(\.commit), [c1, c1])
        XCTAssertEqual(w.relays.values.map(\.asks), [1, 1])
        XCTAssertEqual(deskAndPhone, [c1, c1])
        XCTAssertLessThan(w.now.timeIntervalSince1970, 1_800_000_000 + 600)
        XCTAssertEqual(f.parts.map(\.name), ["vm", "vm2", "Agent Sign Desk", "iPhone"])
        // Quiet: one question a minute for each relay, no writes, and no lines in the log.
        let saves = d.saves, calls = d.statusCalls["rk-vm"]!, lines = w.log.count
        await run(600)
        XCTAssertEqual(d.saves, saves)
        XCTAssertEqual(w.log.count, lines)
        XCTAssertLessThanOrEqual(d.statusCalls["rk-vm"]! - calls, 11)
        XCTAssertTrue(allDone, "the old report of the iPhone starts nothing")
        // Each line says something new.
        for (a, b) in zip(w.log, w.log.dropFirst()) { XCTAssertNotEqual(a, b) }
    }

    func testMacRelay() async {
        begin()
        w.relays["vm2"]!.linux = false
        await run(3600) { allDone }
        XCTAssertTrue(allDone, f.overall)
        XCTAssertEqual(w.relays["vm2"]!.asks, 0)
        XCTAssertEqual(part("rk-vm2").kind, .macRelay)
    }

    func testRelayWithUpdatesOff() async {
        begin()
        w.relays["vm"]!.mode = "off"
        await run(1200)
        XCTAssertEqual(state("rk-vm"), .needsYou)
        XCTAssertEqual(deskAndPhone, [c1, c1], "it does not stop the others")
        XCTAssertEqual(f.overall, "Update 1.5.0: 3 of 4 done")
        w.relays["vm"]!.mode = "on"
        await run(1200) { allDone }
        XCTAssertTrue(allDone, f.overall)
    }

    func testRelayThatRolledBack() async {
        begin()
        w.relays["vm"]!.result = "the relay at \(c1) did not stay up. Rolled back. \(c1) is skipped until a newer release."
        await run(86400 / 2)
        XCTAssertEqual(state("rk-vm"), .failed)
        XCTAssertEqual(w.relays["vm"]!.asks, 1, "not again for the same release")
        XCTAssertEqual(deskAndPhone, [c1, c1])
        w.relays["vm"]!.result = "ok"
        XCTAssertFalse(f.retry("nobody"))
        XCTAssertTrue(f.retry("vm"))
        await run(1200) { allDone }
        XCTAssertTrue(allDone, f.overall)
    }

    /// The module proxy is away for an hour: the desk tries again by itself.
    func testRelayThatCannotBuildForAWhile() async {
        begin()
        w.relays["vm"]!.result = "could not get the Go toolchain or the modules for \(c1). The next check tries again."
        await run(3600)
        XCTAssertEqual(state("rk-vm"), .failed)
        XCTAssertTrue((3...5).contains(w.relays["vm"]!.asks), "\(w.relays["vm"]!.asks)")
        w.relays["vm"]!.result = "ok"
        await run(3600) { allDone }
        XCTAssertTrue(allDone, f.overall)
    }

    /// The timer of a relay finds a release before the desk does.
    func testRelayThatIsNewerThanTheDesk() async {
        for automatic in [true, false] {
            begin(automatic: automatic)
            for r in w.relays.values { r.commit = c1 }
            (w.desk, w.phone) = (c1, c1)
            boot(automatic: automatic)
            await run(120)
            XCTAssertTrue(allDone, f.overall)
            // No answer from the source at first.
            d.problem = "x"
            (w.newest, w.relays["vm"]!.commit) = (c2, c2)
            let checks = d.checks, lines = w.log.count
            await run(1500)
            XCTAssertEqual(d.checks - checks, 3, "one in 10 minutes")
            XCTAssertEqual(part("rk-vm").detail, "Checking for a newer release")
            XCTAssertEqual(w.relays["vm"]!.asks, 0)
            d.problem = nil
            await run(660)
            XCTAssertEqual(f.rollout.target?.commit, c2)
            XCTAssertEqual(state("rk-vm"), .current)
            XCTAssertEqual(w.relays["vm"]!.asks, 0)
            XCTAssertFalse(w.log[lines...].contains { $0.contains("vm ") && $0.contains("failed") })
        }
        // A commit that no check brings starts one check only.
        begin()
        w.desk = c1
        boot()
        (w.relays["vm"]!.commit, w.relays["vm"]!.result) = (c3, "x")
        await run(3 * 3600)
        XCTAssertEqual(d.checks, 1)
        XCTAssertGreaterThan(w.relays["vm"]!.asks, 0, "then it is a relay that is behind")
    }

    func testRelayAwayThenBack() async {
        begin()
        w.relays["vm"]!.up = false
        await run(1200)
        XCTAssertEqual(state("rk-vm"), .waiting)
        XCTAssertEqual(deskAndPhone, [c1, c1])
        w.relays["vm"]!.up = true
        await run(1200) { allDone }
        XCTAssertTrue(allDone, f.overall)
    }

    func testAllRelaysAway() async {
        begin()
        await run(30)
        for r in w.relays.values { r.up = false }
        await run(2 * 3600)
        XCTAssertEqual(state("rk-vm"), .failed)
        XCTAssertEqual(deskAndPhone, [c0, c0], "nothing here changes")
        XCTAssertTrue(part("desk").detail.contains("No relay answers"))
        w.relays["vm"]!.up = true
        await run(1200) { w.phone == c1 }
        XCTAssertEqual(deskAndPhone, [c1, c1])
    }

    /// The desk dies after each action, before it stored the result, and after each number of ticks.
    func testCrashAtEveryStep() async {
        for n in 0..<8 {
            begin()
            w.relays["vm2"]!.linux = false
            var left = n
            d.result = { [unowned self] _ in
                if left == 0 { d.dead = true }
                left -= 1
                return nil
            }
            await run(3600) { d.dead || allDone }
            if d.dead { boot() }
            await run(3600) { allDone }
            XCTAssertTrue(allDone, "crash at action \(n): \(f.overall)")
            XCTAssertEqual(deskAndPhone, [c1, c1])
            XCTAssertEqual(w.relays["vm"]!.asks, 1, "crash at action \(n)")
        }
        for n in 1...40 {
            begin()
            await run(TimeInterval(5 * n))
            boot()
            await run(3600) { allDone }
            XCTAssertTrue(allDone, "crash at tick \(n): \(f.overall)")
        }
    }

    func testDeskThatRollsBack() async {
        begin()
        w.relays = ["vm": World.Relay()]
        w.relays["vm"]!.commit = c1
        d.deskCrashes = true
        await run(86400 / 2)
        XCTAssertEqual(w.desk, c0)
        XCTAssertEqual(state("desk"), .failed)
        XCTAssertEqual(w.phone, c1)
    }

    func testPhoneAwayThenBack() async {
        begin()
        w.phoneThere = false
        await run(3 * 3600)
        XCTAssertEqual(part("iphone").detail, FleetPlan.phoneAway)
        XCTAssertEqual(state("iphone"), .waiting)
        XCTAssertEqual(d.actions.filter { $0 == .buildPhone }.count, 1, "the build is kept")
        XCTAssertLessThanOrEqual(d.actions.count, 38, "one look in 5 minutes")
        let lines = w.log.count
        await run(3600)
        XCTAssertEqual(w.log.count, lines, "a look changes nothing")
        w.phoneThere = true
        await run(600) { allDone }
        XCTAssertTrue(allDone)
        // A report of an old app does not start the same release again. Retry does.
        w.phone = c0
        w.phoneSeen = Int(w.now.timeIntervalSince1970) + 3600
        await run(6 * 3600)
        XCTAssertEqual(d.actions.filter { $0 == .buildPhone }.count, 1)
        XCTAssertTrue(f.retry("iphone"))
        await run(600) { w.phone == c1 }
        XCTAssertEqual(w.phone, c1)
        XCTAssertEqual(d.actions.filter { $0 == .buildPhone }.count, 2)
    }

    /// An iPad with an old app calls after the iPhone, all day.
    func testAnotherDeviceStartsNothing() async {
        begin()
        for _ in 0..<(86400 / 60) {
            w.phoneSeen = Int(w.now.timeIntervalSince1970)
            w.pad = (c0, w.phoneSeen + 1)
            await run(60)
        }
        XCTAssertEqual(d.actions.filter { $0 == .buildPhone }.count, 1)
        XCTAssertTrue(allDone, f.overall)
        XCTAssertEqual(part("iphone").device, "iPhone")
        // One more for the next release.
        w.newest = c2
        await d.check()
        await run(3600) { allDone }
        XCTAssertTrue(allDone, f.overall)
        await run(3600)
        XCTAssertEqual(d.actions.filter { $0 == .buildPhone }.count, 1, "this desk started with the new release")
    }

    /// The release stops every relay, and only the proxy in front of them answers.
    func testAllRelaysDeadBehindTheirProxy() async {
        begin()
        await run(30)
        for r in w.relays.values { r.proxy = true }
        await run(3 * 3600)
        XCTAssertEqual(deskAndPhone, [c0, c0])
        XCTAssertEqual(state("rk-vm"), .failed)
        XCTAssertTrue(part("desk").detail.contains("No relay answers"))
        XCTAssertFalse(part("rk-vm").next!.contains("pair"))
        for r in w.relays.values { r.proxy = false }
        await run(3600) { allDone }
        XCTAssertTrue(allDone, f.overall)
    }

    func testRelayThatBuildsForEver() async {
        begin()
        w.relays["vm"]!.state = "building"
        w.relays["vm"]!.ends = .distantFuture
        await run(3000)
        XCTAssertEqual(state("rk-vm"), .failed)
        let lines = w.log.filter { $0.hasPrefix("vm ") }.count
        await run(6 * 3600)
        XCTAssertEqual(state("rk-vm"), .failed)
        XCTAssertEqual(w.log.filter { $0.hasPrefix("vm ") }.count, lines, "the row does not change")
        XCTAssertEqual(deskAndPhone, [c1, c1])
    }

    /// The desk stops while the script installs the relay on this Mac. The script goes on.
    func testRestartWhileTheRelayScriptRuns() async {
        for wait in [65, 80, 100, 120] {
            begin()
            w.relays = ["mac": World.Relay()]
            w.relays["mac"]!.linux = false
            await run(3600) { !d.actions.isEmpty }
            await run(TimeInterval(wait))
            let ran = w.script != nil
            boot()
            await run(30)
            XCTAssertEqual(d.actions.filter { $0 == .installMacRelay("rk-mac") }.count, ran ? 1 : 0, "at \(wait) s")
            await run(3600) { allDone }
            XCTAssertTrue(allDone, "at \(wait) s: \(f.overall)")
        }
    }

    func testACardThatOpensDuringAStep() async {
        for step in ["mac", "desk", "iphone"] {
            begin()
            w.relays["vm2"]!.linux = false
            func now() -> Bool {
                switch d.actions.last {
                case .installMacRelay: return step == "mac"
                case .installDesk: return step == "desk"
                case .installPhone: return step == "iphone"
                default: return false
                }
            }
            await run(3600, until: now)
            XCTAssertTrue(now(), step)
            w.card = true
            await run(1800)
            XCTAssertEqual(w.phone, c0, step)
            XCTAssertEqual(w.desk, step == "iphone" ? c1 : c0, step)
            XCTAssertEqual(w.relays["vm2"]!.commit, step == "mac" ? c0 : c1, step)
            w.card = false
            await run(3600) { allDone }
            XCTAssertTrue(allDone, f.overall)
        }
        // A request that only the iPhone can answer.
        begin()
        w.relays["vm"]!.pending = 1
        await run(3600)
        XCTAssertEqual(deskAndPhone, [c1, c0])
        XCTAssertEqual(part("iphone").detail, "Waits for an open request on vm")
        w.relays["vm"]!.pending = 0
        await run(3600) { allDone }
        XCTAssertTrue(allDone, f.overall)
    }

    func testNothingStartsHereBeforeAGoodCheck() async {
        begin()
        d.checked = false
        await run(3600)
        XCTAssertEqual(w.relays["vm"]!.commit, c1)
        XCTAssertEqual(deskAndPhone, [c0, c0])
        d.checked = true
        await run(3600) { allDone }
        XCTAssertTrue(allDone, f.overall)
    }

    /// The next release comes while Xcode runs.
    func testNewerReleaseDuringTheIPhoneBuild() async {
        begin()
        await run(3600) { d.actions.last == .buildPhone }
        await run(30)
        w.newest = c2
        await d.check()
        await run(7200) { allDone }
        XCTAssertEqual(f.overall, "Everything is up to date (1.6.0)")
        XCTAssertEqual(deskAndPhone, [c2, c2])
    }

    func testBuildFailure() async {
        begin()
        w.desk = c1
        boot()
        for r in w.relays.values { r.commit = c1 }
        d.result = { $0 == .buildPhone ? .failed("The build of the iPhone app failed", next: nil) : nil }
        await run(3600)
        XCTAssertEqual(state("iphone"), .failed)
        XCTAssertEqual(d.actions.count, 4, "at 0, 5, 15, and 35 minutes")
        XCTAssertEqual(f.overall, "Update 1.5.0: 3 of 4 done")
        d.result = { _ in nil }
        f.retry("iphone")
        await run(600) { allDone }
        XCTAssertTrue(allDone)
    }

    func testProfileThatEnds() async {
        begin()
        await run(3600) { allDone }
        let builds = { [unowned self] in d.actions.filter { $0 == .buildPhone }.count }
        let before = builds()
        w.now += 340 * 86400
        await run(300)
        XCTAssertEqual(builds(), before)
        w.now += 12 * 86400
        await run(300) { allDone && builds() > before }
        XCTAssertEqual(builds(), before + 1, "14 days before the end, with no new release")
    }

    func testAutomaticUpdatesOff() async {
        begin(automatic: false)
        await run(3600)
        XCTAssertEqual(d.actions, [])
        XCTAssertEqual(f.overall, "Update 1.5.0 is available")
        w.newest = c2
        f.updateAll()
        // The check of the click finds the newer release, and the click covers it.
        await run(3600) { allDone }
        XCTAssertEqual(f.overall, "Everything is up to date (1.6.0)")
        await run(5)
        XCTAssertFalse(f.rollout.owner, "the next release waits for the owner again")
    }

    func testRequestsOfTheCommandLine() async {
        begin(automatic: false)
        d.asked = [.retry("vm"), .retry("nobody")]
        await run(10)
        d.asked = [.retry("vm")]
        await run(900)
        XCTAssertEqual(w.relays["vm"]!.commit, c1)
        XCTAssertEqual(w.relays["vm2"]!.commit, c0)
        XCTAssertTrue(w.log.contains("no part with the name nobody"))
        d.asked = [.all]
        await run(3600) { allDone }
        XCTAssertTrue(allDone, f.overall)
    }

    func testNewerReleaseDuringTheUpdate() async {
        for start in [10, 60, 130, 190, 200] {
            begin()
            await run(TimeInterval(start))
            w.newest = c2
            await d.check()
            await run(2 * 3600) { allDone }
            XCTAssertEqual(f.overall, "Everything is up to date (1.6.0)", "at \(start) s")
            XCTAssertEqual(deskAndPhone, [c2, c2])
        }
    }

    /// Two Macs with the same relays and the same iPhone.
    func testTwoDesks() async {
        begin()
        let other = World()
        other.relays = w.relays
        let d2 = Worker(other), f2 = FleetState(worker: d2)
        for _ in 0..<400 {
            w.pass(5)
            other.now = w.now
            other.pass(0)
            (other.phone, other.phoneSeen) = (w.phone, w.phoneSeen)
            await f.tick()
            await f2.tick()
            await f.settle { self.d.asleep }
            await f2.settle { d2.asleep }
            w.phone = max(w.phone, other.phone)
            if w.desk != d.running { boot() }
            d2.running = other.desk
        }
        XCTAssertTrue(allDone, f.overall)
        XCTAssertEqual(f2.overall, "Everything is up to date (1.5.0)")
        XCTAssertLessThanOrEqual(w.relays["vm"]!.asks, 2)
    }

    func testSleep() async {
        begin()
        await run(30)
        // The relay builds while the Mac sleeps for 3 hours, and it takes longer than usual.
        w.relays["vm"]!.ends = w.now + 3 * 3600 + 60
        w.now += 3 * 3600
        await run(20)
        XCTAssertEqual(state("rk-vm"), .updating)
        await run(1200) { allDone }
        XCTAssertTrue(allDone, f.overall)
    }

    // MARK: TestFlight

    /// Every part but the iPhone has the release.
    private func beginTestFlight(_ d: PhoneDelivery, automatic: Bool = true) {
        begin(automatic: automatic)
        w.desk = c1
        w.relays.values.forEach { $0.commit = c1 }
        w.app = ("testflight", "1.0", Int(w.now.timeIntervalSince1970) + 80 * 86400)
        boot(automatic: automatic)
        self.d.delivery = d
    }
    private let ask = PhoneDelivery(channel: .testflight, upload: .ask), auto = PhoneDelivery(channel: .testflight, upload: .auto, consent: 1)
    private func restart() {
        let delivery = d.delivery
        boot(automatic: d.automatic)
        d.delivery = delivery
    }
    /// The owner taps Update in TestFlight, and opens the app.
    private func installFromTestFlight() {
        let u = part("iphone").upload!
        (w.phone, w.phoneSeen) = (u.commit, Int(w.now.timeIntervalSince1970))
        w.app = ("testflight", u.number, Int(u.ends!.timeIntervalSince1970))
    }

    func testTestFlightWithTouchID() async {
        beginTestFlight(ask)
        await run(6 * 3600)
        XCTAssertEqual(part("iphone").reason, .ready)
        XCTAssertEqual(d.actions, [.archivePhone], "no prompt by itself, and one build")
        f.updateAll()
        await run(600)
        XCTAssertEqual(w.uploads, 0, "Update everything is no consent")
        d.asked = [.upload]
        await run(300)
        XCTAssertEqual(w.apple, ["2.0": "hash 2.0"])
        XCTAssertEqual(part("iphone").reason, .inTestFlight)
        XCTAssertEqual(f.overall, "Update 1.5.0: 3 of 4 done")
        await run(2 * 86400)
        XCTAssertEqual(state("iphone"), .waiting, "never a failure")
        XCTAssertTrue(part("iphone").next!.contains("open Agent Sign once"))
        installFromTestFlight()
        await run(120)
        XCTAssertTrue(allDone, f.overall)
        XCTAssertEqual(w.uploads, 1)
        d.asked = [.upload]
        await run(10)
        XCTAssertTrue(w.log.contains("no iPhone app waits for an upload, or there is no upload key"))
    }

    func testTestFlightAlone() async {
        beginTestFlight(auto)
        w.answer = .processing
        w.relays["vm"]!.pending = 1
        await run(3600)
        XCTAssertEqual(w.uploads, 0, "a request is open")
        w.relays["vm"]!.pending = 0
        await run(600)
        XCTAssertEqual(part("iphone").reason, .appleChecks)
        func asks() -> Int { d.actions.filter { if case .askApple = $0 { true } else { false } }.count }
        await run(3 * 3600)
        let before = asks()
        XCTAssertLessThanOrEqual(before, 130, "once a minute for 2 hours")
        await run(3600)
        XCTAssertLessThanOrEqual(asks() - before, 7, "then every 10 minutes")
        // The next release comes. The old build goes on, and the new one follows.
        w.newest = c2
        await d.check()
        w.relays.values.forEach { $0.commit = c2 }
        w.desk = c2
        restart()
        await run(1200)
        XCTAssertEqual(w.uploads, 1)
        let ends = w.now + 88 * 86400
        w.answer = .inTestFlight(ends)
        await run(1800)
        XCTAssertEqual(w.apple.keys.sorted(), ["2.0", "3.0"])
        XCTAssertEqual(part("iphone").upload?.ends, ends, "Apple's date")
        installFromTestFlight()
        await run(120)
        XCTAssertTrue(allDone, f.overall)
    }

    /// With Touch ID for each upload, nobody can ask Apple after some minutes. Apple can refuse the build then.
    func testNobodyCanAskApple() async {
        for automatic in [true, false] {
            beginTestFlight(ask, automatic: automatic)
            w.answer = .cannotAsk
            f.updateAll()
            await run(300)
            f.sendPhone()
            await run(300)
            XCTAssertEqual(state("iphone"), .waiting)
            XCTAssertEqual(part("iphone").reason, .sent)
            XCTAssertTrue(FleetPlan.words(part("iphone")).contains("1.5.0 was sent to Apple. When TestFlight shows it"))
            await run(2 * 86400)
            XCTAssertTrue(part("iphone").next!.contains("choose Try again"))
            f.updateAll()
            await run(3600)
            XCTAssertEqual(d.actions.filter { $0 == .archivePhone }.count, 1, "Update everything builds no second one")
            // Retry builds it again, also when the first try fails.
            d.result = { $0 == .archivePhone ? .failed("x", next: nil) : nil }
            f.retry("iphone")
            await run(20)
            XCTAssertEqual(state("iphone"), .failed)
            d.result = { _ in nil }
            f.retry("iphone")
            await run(600)
            XCTAssertEqual(part("iphone").reason, .ready)
            f.sendPhone()
            await run(300)
            XCTAssertEqual(w.apple.keys.sorted(), ["2.0", "2.1"])
            installFromTestFlight()
            await run(120)
            XCTAssertTrue(allDone, f.overall)
        }
    }

    func testAppleDoesNotFinish() async {
        beginTestFlight(auto)
        w.answer = .processing
        await run(25 * 3600)
        XCTAssertEqual(state("iphone"), .failed)
        XCTAssertEqual(part("iphone").reason, .timeout)
        XCTAssertEqual(w.uploads, 1)
        // Retry asks one more time, then builds the same release again.
        let asks = d.actions.count
        f.retry("iphone")
        await run(600)
        XCTAssertEqual(d.actions.dropFirst(asks).prefix(3).map { if case .askApple = $0 { "ask" } else if case .uploadPhone = $0 { "upload" } else { "archive" } }, ["ask", "archive", "upload"])
        XCTAssertEqual(w.apple.keys.sorted(), ["2.0", "2.1"])
        XCTAssertEqual(part("iphone").reason, .appleChecks)
        await run(25 * 3600)
        XCTAssertEqual(part("iphone").reason, .timeout, "it does not go on by itself")
        // The next release does not wait for it.
        w.newest = c2
        await d.check()
        w.relays.values.forEach { $0.commit = c2 }
        w.desk = c2
        restart()
        await run(1800)
        XCTAssertEqual(w.apple.keys.sorted(), ["2.0", "2.1", "3.0"])
    }

    /// A key that does not open, for example on a locked Mac, starts no loop.
    func testTheUploadKeyDoesNotOpen() async {
        beginTestFlight(auto)
        d.result = { if case .uploadPhone = $0 { .needsYou("Nothing was sent", next: "x", .keyClosed) } else { nil } }
        await run(3600)
        XCTAssertEqual(part("iphone").reason, .keyClosed)
        let tries = d.actions.filter { if case .uploadPhone = $0 { true } else { false } }.count
        XCTAssertTrue((10...12).contains(tries), "\(tries)")
        d.result = { _ in nil }
        await run(400)
        XCTAssertEqual(w.apple, ["2.0": "hash 2.0"], "the same build")
    }

    /// Nothing goes to Apple when the disk does not have the start of the upload.
    func testAFullDiskStopsTheUpload() async {
        beginTestFlight(ask)
        await run(300)
        d.full = true
        f.sendPhone()
        await run(60)
        XCTAssertEqual(w.uploads, 0)
        XCTAssertEqual(state("iphone"), .needsYou)
        XCTAssertNil(part("iphone").upload)
        d.full = false
        await run(600)
        XCTAssertEqual(part("iphone").reason, .ready, "the same build waits for a new click")
        f.sendPhone()
        await run(60)
        XCTAssertEqual(w.apple, ["2.0": "hash 2.0"])
    }

    /// A newer release comes while the Touch ID prompt is open: the old one does not go.
    func testANewerReleaseDuringTouchID() async {
        beginTestFlight(ask)
        await run(300)
        d.prompt = 60
        f.sendPhone()
        await run(20)
        w.newest = c2
        await d.check()
        await run(20)
        XCTAssertEqual(f.rollout.target?.commit, c2)
        await run(60)
        XCTAssertEqual(w.uploads, 0)
        XCTAssertNil(part("iphone").upload)
    }

    /// The desk stops before the upload is saved, during it, and after Apple took the file.
    func testCrashAroundTheUpload() async {
        for wait in stride(from: 10, through: 240, by: 5) {
            beginTestFlight(auto)
            await run(TimeInterval(wait))
            restart()
            await run(3600) { part("iphone").reason == .inTestFlight }
            XCTAssertEqual(part("iphone").reason, .inTestFlight, "at \(wait) s")
            XCTAssertEqual(w.apple.count, 1, "at \(wait) s: one build only")
        }
        // Somebody else sent this number: the next one goes.
        beginTestFlight(auto)
        w.apple["2.0"] = "other"
        await run(1800)
        XCTAssertEqual(w.apple, ["2.0": "other", "2.1": "hash 2.1"])
    }

    func testTheNinetyDays() async {
        for (delivery, automatic) in [(auto, true), (ask, true), (auto, false)] {
            beginTestFlight(delivery, automatic: automatic)
            f.updateAll()
            await run(300)
            f.sendPhone()
            await run(300)
            installFromTestFlight()
            await run(120)
            XCTAssertTrue(allDone, f.overall)
            w.now += 75 * 86400
            await run(600)
            XCTAssertTrue(allDone, f.overall)
            w.now += 86400
            await run(600)
            guard automatic, delivery.auto else {
                XCTAssertEqual(w.uploads, 1)
                XCTAssertEqual(state("iphone"), .needsYou)
                XCTAssertEqual(part("iphone").reason, .expires)
                XCTAssertTrue(part("iphone").detail.contains("stops working on"))
                continue
            }
            XCTAssertEqual(w.apple.keys.sorted(), ["2.0", "2.1"], "the same release, without a new one")
            XCTAssertEqual(part("iphone").reason, .inTestFlight, "the old copy has the commit, but it ends")
            installFromTestFlight()
            await run(120)
            XCTAssertTrue(allDone, f.overall)
            await run(86400)
            XCTAssertEqual(w.uploads, 2)
        }
    }

    /// An older relay does not send what the app says about itself. A clock goes back.
    func testTestFlightWithAnOlderRelayAndAnotherClock() async {
        beginTestFlight(auto)
        w.app = nil
        await run(300)
        w.now -= 86400
        await run(600)
        XCTAssertEqual(part("iphone").reason, .inTestFlight)
        w.phone = c1
        await run(120)
        XCTAssertTrue(allDone, f.overall)
        XCTAssertEqual(w.uploads, 1)
        // The rebuild has the same commit, so this relay cannot say that the iPhone has it.
        w.now += 77 * 86400
        await run(600)
        XCTAssertEqual(w.uploads, 2)
        guard case .askApple = d.actions.last else { return XCTFail("no question") }
        XCTAssertEqual(part("iphone").reason, .inTestFlight)
        XCTAssertTrue(part("iphone").next!.contains("Open TestFlight"))
        restart()
        await run(2 * 86400)
        XCTAssertEqual(state("iphone"), .waiting)
        XCTAssertEqual(w.uploads, 2)
        // The relay is new now.
        installFromTestFlight()
        await run(120)
        XCTAssertTrue(allDone, f.overall)
    }

    /// A relay reports a commit that this Mac does not know. With the checks off, that asks nobody.
    func testNoCheckByItselfWithTheChecksOff() async {
        begin(automatic: false)
        d.checksByItself = false
        w.relays["vm"]!.commit = c3
        await run(3600)
        XCTAssertEqual(d.checks, 0)
        f.updateAll()
        await run(10)
        XCTAssertGreaterThan(d.checks, 0, "a click checks")
    }

    func testUnpairedRelayGoesAway() async {
        begin()
        await run(10)
        w.relays["vm2"] = nil
        await run(10)
        XCTAssertEqual(f.parts.map(\.id), ["rk-vm", "desk", "iphone"])
        d.problem = "x"
        await run(5)
        XCTAssertTrue(f.overall == "Could not check for updates" && f.rollout.problem == "x")
    }
}
#endif
