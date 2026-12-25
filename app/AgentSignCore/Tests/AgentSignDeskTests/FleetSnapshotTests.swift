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
}
#endif
