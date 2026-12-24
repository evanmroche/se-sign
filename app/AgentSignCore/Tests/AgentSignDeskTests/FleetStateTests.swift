#if os(macOS)
import Foundation
import XCTest
@testable import AgentSignCore
@testable import agent_sign_desk

private let c0 = String(repeating: "a", count: 40), c1 = String(repeating: "b", count: 40), c2 = String(repeating: "c", count: 40)
private let releases = [c0: "1.4.0", c1: "1.5.0", c2: "1.6.0"]

/// Relays, a Mac, and an iPhone that behave like the real ones, with a clock that the test moves.
@MainActor
private final class World {
    final class Relay {
        var commit = c0, mode = "on", state = "idle", target = "", error = "", checked = 1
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
    var disk: Data?
    var log: [String] = []

    /// Time passes: the updaters of the relays end.
    func pass(_ s: TimeInterval) {
        now += s
        for r in relays.values { finish(r) }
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
    var asked: [FleetPlan.Request] = []
    var actions: [FleetPlan.Action] = []
    var saves = 0, statusCalls: [String: Int] = [:]
    var running: String
    var deskCrashes = false
    /// Replaces the result of an action.
    var result: ((FleetPlan.Action) -> FleetPlan.Outcome?) = { _ in nil }
    /// The process is dead: nothing it does counts.
    var dead = false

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
        guard r.up else {
            var e = RelayError("no answer")
            e.unreachable = true
            throw e
        }
        let d: [String: Any] = ["version": releases[r.commit]!, "commit": r.commit, "os": r.linux ? "linux" : "darwin", "started": 1, "protocol": 1, "extra": true,
                                "update": ["mode": r.linux ? r.mode : "local", "state": r.state, "target": r.target, "error": r.error, "checked": r.checked],
                                "devices": [["device": "iPhone", "version": "\(releases[w.phone]!)+\(w.phone)", "seen": w.phoneSeen], ["device": "mac-desk", "version": "", "seen": 0]]]
        return try JSONDecoder().decode(RelayStatus.self, from: JSONSerialization.data(withJSONObject: d))
    }

    func deskVersion() async -> String { "\(releases[running]!)+\(running)" }
    func crashed(_ t: FleetPlan.Target) -> Bool { deskCrashes }
    func standing(_ k: FleetPlan.Kind, commit: String, _ t: FleetPlan.Target) async -> FleetPlan.Standing { commit < t.commit ? .behind : .current }
    func check() async { look() }
    func requests() -> [FleetPlan.Request] {
        defer { asked = [] }
        return asked
    }
    func load() -> FleetPlan.Rollout? { w.disk.map { try! JSONDecoder().decode(FleetPlan.Rollout.self, from: $0) } }
    func save(_ r: FleetPlan.Rollout) {
        guard !dead else { return }
        saves += 1
        w.disk = try! JSONEncoder().encode(r)
    }
    func log(_ line: String) { w.log.append(line) }

    func run(_ a: FleetPlan.Action, _ t: FleetPlan.Target, began: @escaping @MainActor () -> Void) async -> FleetPlan.Outcome {
        guard !dead else { return .waiting("dead") }
        actions.append(a)
        if let o = result(a) { return o }
        switch a {
        case .ask(let id):
            let r = relay(id)
            r.asks += 1
            if r.ends == nil { (r.state, r.ends) = ("building", w.now + 120) }
        case .installMacRelay(let id):
            began()
            relay(id).commit = t.commit
        case .installDesk:
            began()
            w.desk = t.commit
        case .buildPhone:
            began()
            return .built(.init(commit: t.commit, path: "/kept.app", profileMade: w.now, profileEnds: w.now + 365 * 86400))
        case .installPhone:
            guard w.phoneThere else { return .waiting(FleetPlan.phoneAway) }
            began()
            // The relays hear of it only when the app calls them.
            w.phone = t.commit
        }
        return .done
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
            await f.settle()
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
        XCTAssertEqual(f.overall, "Update 1.5.0: 3 of 4 done, 1 needs you")
        w.relays["vm"]!.mode = "on"
        await run(1200) { allDone }
        XCTAssertTrue(allDone, f.overall)
    }

    func testRelayThatRolledBack() async {
        begin()
        w.relays["vm"]!.result = "the new relay did not answer"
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
        // An old app that calls a relay later is a real old app.
        w.phone = c0
        w.phoneSeen = Int(w.now.timeIntervalSince1970) + 3600
        await run(600) { d.actions.filter { $0 == .buildPhone }.count == 2 }
        XCTAssertEqual(d.actions.filter { $0 == .buildPhone }.count, 2)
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
        XCTAssertEqual(f.overall, "Update 1.5.0: 3 of 4 done, 1 failed")
        d.result = { _ in nil }
        f.retry("iphone")
        await run(60)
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
        XCTAssertEqual(f.overall, "Update 1.5.0 is available: 0 of 4 parts have it")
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
            (other.phone, other.phoneSeen) = (w.phone, w.phoneSeen)
            await f.tick()
            await f2.tick()
            await f.settle()
            await f2.settle()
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

    func testUnpairedRelayGoesAway() async {
        begin()
        await run(10)
        w.relays["vm2"] = nil
        await run(10)
        XCTAssertEqual(f.parts.map(\.id), ["rk-vm", "desk", "iphone"])
        d.problem = "x"
        await run(5)
        XCTAssertTrue(f.overall.hasSuffix(". x"))
    }
}
#endif
