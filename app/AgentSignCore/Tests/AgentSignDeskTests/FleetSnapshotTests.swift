#if os(macOS)
import Combine
import Foundation
import XCTest
@testable import AgentSignCore
@testable import AgentSignDeskUI
@testable import agent_sign_desk

private let c0 = String(repeating: "a", count: 40), c1 = String(repeating: "b", count: 40)

@MainActor
final class FleetSnapshotTests: XCTestCase {
    private var dir: URL!
    private var saved: Any?

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        saved = UserDefaults.standard.object(forKey: DeskSettings.autoKey)
    }

    override func tearDown() async throws {
        UserDefaults.standard.set(saved, forKey: DeskSettings.autoKey)
        try? FileManager.default.removeItem(at: dir)
    }

    func testEachReasonHasItsOwnPhase() throws {
        let own: [PartPhase] = [.current, .unchanged, .notSeen]
        for p in PartPhase.allCases where !own.contains(p) {
            let r = try XCTUnwrap(FleetPlan.Reason(rawValue: "\(p)"), "\(p)")
            XCTAssertEqual(PartPhase(r), p)
        }
    }

    func testAPart() {
        let t = FleetPlan.Target(commit: c1, release: "1.5.0")
        var p = FleetPlan.Part(id: "rk", name: "vm", kind: .relay)
        XCTAssertEqual(PartSnapshot(p, target: t).phase, .notSeen)
        (p.version, p.state) = ("1.5.0+\(c1)", .current)
        XCTAssertEqual(PartSnapshot(p, target: t).phase, .current)
        p.version = "1.4.0+\(c0)"
        XCTAssertEqual(PartSnapshot(p, target: t).phase, .unchanged)
        let at = Date(timeIntervalSince1970: 5)
        (p.state, p.reason, p.detail, p.since, p.nextTry) = (.updating, .building, "raw", at, at + 1)
        XCTAssertEqual(PartSnapshot(p, target: t), PartSnapshot(id: "rk", name: "vm", kind: .relay, version: "1.4.0+\(c0)", state: .updating,
                                                               phase: .building, step: PartStep(2, of: 4), started: at, nextTry: at + 1, rawReason: "raw"))
    }

    func testTheReleasePhase() {
        let next = Date(timeIntervalSince1970: 9)
        func phase(_ p: Updater.Phase, everChecked: Bool = true, trusted: Bool = true, checkFailed: Bool = false, canUpdate: Bool = true,
                   noSigners: Bool = false, noRelay: Bool = false) -> ReleasePhase {
            ReleasePhase(p, everChecked: everChecked, trusted: trusted, checkFailed: checkFailed, canUpdate: canUpdate, noSigners: noSigners,
                         next: next, noRelay: noRelay)
        }
        XCTAssertEqual(phase(.idle, everChecked: false), .unchecked)
        XCTAssertEqual(phase(.checking, noRelay: true), .checking)
        XCTAssertEqual(phase(.upToDate), .current)
        XCTAssertEqual(phase(.notRelease(c0)), .notARelease)
        XCTAssertEqual(phase(.available(c0)), .available)
        XCTAssertEqual(phase(.available(c0), noRelay: true), .stopped)
        XCTAssertEqual(phase(.failed("x"), checkFailed: true), .checkFailed(next: next))
        XCTAssertEqual(phase(.failed("x")), .available, "the install failed, not the check")
        XCTAssertEqual(phase(.refused("x"), trusted: false, checkFailed: true, noRelay: true), .refused)
        XCTAssertEqual(phase(.refused("x")), .available, "a release that crashed before is not a refused one")
        XCTAssertEqual(phase(.idle, canUpdate: false), .unavailable)
        XCTAssertEqual(phase(.idle, canUpdate: false, noSigners: true), .noSigners)
    }

    func testTheFeedFollowsTheEngine() async {
        let store = DeskStore(dir: dir), state = DeskState(store: store), updater = Updater()
        let fleet = FleetState(worker: DeskFleet(store: store, updater: updater))
        let feed = FleetFeed(model: state.model, updater: updater, fleet: fleet)
        defer { withExtendedLifetime(feed) {} }
        XCTAssertEqual(state.model.snapshot.fleet.summary, updater.summary)
        XCTAssertFalse(state.model.snapshot.fleet.canUpdate, "a test is not an installed app")

        updater.phoneNote = "waits"
        for _ in 0..<1000 where state.model.snapshot.fleet.phoneNote == nil { await Task.yield() }
        XCTAssertEqual(state.model.snapshot.fleet.phoneNote, "waits")

        for on in [true, false] {
            state.model.actions.setAutomatic(on)
            XCTAssertEqual(state.model.snapshot.fleet.automatic, on)
            XCTAssertEqual(UserDefaults.standard.bool(forKey: DeskSettings.autoKey), on)
        }
    }

    func testTheSnapshotChangesOnlyWithNews() throws {
        let store = DeskStore(dir: dir)
        try store.savePins(["SHA256:b": "web", "SHA256:a": "web", "SHA256:c": "db"])
        let state = DeskState(store: store)
        XCTAssertEqual(state.model.snapshot.hosts.map(\.id), ["SHA256:c", "SHA256:a", "SHA256:b"])
        state.record([], reachable: [:])
        var changes = 0
        let watch = state.model.objectWillChange.sink { changes += 1 }
        defer { watch.cancel() }
        state.record([], reachable: [:])
        XCTAssertEqual(changes, 0, "a poll with no news must not draw the window again")
        state.record((1...60).map { DeskEvent("vm login \"\($0)\": denied", .denied) } + [DeskEvent("vm presence")], reachable: [:])
        XCTAssertEqual(state.model.snapshot.recent.count, DeskSnapshot.maxRecent)
        XCTAssertEqual(state.model.snapshot.recent.last?.summary, "\"60\": denied")
    }

    // MARK: What the desk remembers

    private func settle(_ what: String, _ ok: () -> Bool) async throws {
        for _ in 0..<500 where !ok() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(ok(), what)
    }

    func testTheSnapshotShowsWhatIsStored() async throws {
        let store = DeskStore(dir: dir), fp = "SHA256:AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE", now = Date()
        var relay = Relay(name: "vm", url: URL(string: "https://vm.test")!, key: Data(repeating: 7, count: 32).base64URL)
        relay.device = "mac-desk"
        try store.saveRelays([relay])
        try store.saveKeys([.init(name: "mac-git", line: "x", source: .enclave, protection: .touchID, biometry: "old")])
        try store.updateData {
            $0.relays[relay.rk] = RelayRecord(lastAnswer: now, fault: RelayFault(RelayError("unauthorized", status: 401), at: now), sentKeys: ["mac-git": "x"])
            $0.access = [OpenAccess(id: "a", relay: "vm", rk: relay.rk, key: "yk-ca", until: now + 60),
                         OpenAccess(id: "over", relay: "vm", rk: relay.rk, key: "yk-ca", until: now - 1)]
        }
        Biometry.read = { "new" }
        defer { Biometry.read = { Biometry.state(of: .init()) } }
        let state = DeskState(store: store), model = state.model
        var s: DeskSnapshot { model.snapshot }
        XCTAssertEqual(s.relays[0].lastAnswer, now)
        XCTAssertFalse(s.relays[0].unpaired, "not asked yet")
        state.record([], reachable: [relay.rk: false])
        XCTAssertTrue(s.relays[0].unpaired)
        XCTAssertEqual(s.relays[0].problem, "unauthorized")
        XCTAssertEqual(s.relays[0].unsentKeys, [])
        XCTAssertEqual(s.relays[0].device, "mac-desk")
        state.record([], reachable: [relay.rk: true])
        XCTAssertNil(s.relays[0].problem)
        XCTAssertNil(s.relays[0].lastAnswer, "it changes with each poll, so only for a relay that is away")
        XCTAssertEqual(s.access.map(\.id), ["a"])
        XCTAssertNil(s.unreadableFile)
        try await settle("a dead key") { s.keys.first?.dead == true }

        XCTAssertNil(model.actions.trustHost(fp, "db-01"))
        XCTAssertNotNil(model.actions.trustHost("SHA256:x", "db-01"))
        XCTAssertNotNil(s.hosts.first?.trusted)
        XCTAssertNotNil(model.actions.renameHost([fp], "a b"))
        XCTAssertNil(model.actions.renameHost([fp], "db-02"))
        XCTAssertEqual(s.hosts.map(\.name), ["db-02"])
        XCTAssertNil(model.actions.removeHost([fp]))
        XCTAssertEqual(s.hosts, [])
        XCTAssertNotNil(model.actions.setDeviceName(""))
        XCTAssertNil(model.actions.setDeviceName("Mac mini"))
        XCTAssertEqual(s.device, "Mac mini")
        try await settle("the history") {
            state.refresh()
            return s.history.map(\.content) == [.event(.removedHost, "db-02"), .event(.trusted, "db-01")]
        }
        XCTAssertTrue(model.actions.exportHistory().contains("Trusted db-01"))
        // The command line writes too.
        store.log(.madeKey, "mac-login")
        try await settle("a new entry of another process") {
            state.refresh()
            return s.history.count == 3
        }

        let no = await model.actions.sendKeys("none")
        XCTAssertNotNil(no)
        let gone = await model.actions.removeRelay("none")
        XCTAssertEqual(gone, .failure(DeskKeyRules.Refusal("no paired relay named none")))
        XCTAssertFalse(s.keyBusy)

        try Data("{".utf8).write(to: dir.appendingPathComponent("keys.json"))
        state.refresh()
        XCTAssertEqual(s.unreadableFile, dir.appendingPathComponent("keys.json").path)
    }

    func testTheOtherDevices() {
        func relay(_ n: UInt8, _ device: String?) -> Relay {
            var r = Relay(name: "r\(n)", url: URL(string: "https://r.test")!, key: Data(repeating: n, count: 32).base64URL)
            r.device = device
            return r
        }
        let a = relay(1, "mini"), b = relay(2, nil)
        let devices: [String: [RelayStatus.Device]] = [
            a.rk: [.init(device: "mini"), .init(device: "mac-desk", version: "1.3.0+\(c0)", seen: 5), .init(device: "iPhone"), .init(device: "work", channel: "testflight"),
                   .init(device: "bad\u{202e}x", version: "run this")],
            b.rk: [.init(device: "mac-desk", version: "1.4.0+\(c1)", seen: 9), .init(device: "mini", version: "1.4.0+\(c1)"), .init(device: "Ann's iPad")],
            "gone": [.init(device: "nobody")],
        ]
        let all = OtherDevice.all(devices, relays: [a, b], device: "mac-desk", phone: "iPhone")
        XCTAssertEqual(all, [
            OtherDevice(name: "Ann's iPad", isMac: false), OtherDevice(name: "bad\u{FFFD}x", isMac: true),
            // This Mac has the name "mac-desk" on b only, and "mini" on a only.
            OtherDevice(name: "mac-desk", isMac: true, version: "1.3.0+\(c0)"), OtherDevice(name: "mini", isMac: true, version: "1.4.0+\(c1)"),
            OtherDevice(name: "work", isMac: false),
        ])
    }
}
#endif
