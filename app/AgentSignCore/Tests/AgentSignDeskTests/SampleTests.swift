#if os(macOS) && DEBUG
import AgentSignCore
import CoreGraphics
import XCTest
@testable import AgentSignDeskUI

@MainActor
final class SampleTests: XCTestCase {
    func testEverySampleIsAListedStateOnce() {
        XCTAssertEqual(SampleRegistry.problems, [])
        // The runtime finds the sets of each module, or the line above proves nothing.
        let ids = SampleRegistry.all.map(\.id)
        XCTAssert(ids.contains("selftest.controls") && ids.contains("desk.ready"), "\(ids)")
    }

    func testTheListHasEachStateOnce() {
        let ids = SampleState.all.map(\.id)
        XCTAssertGreaterThan(ids.count, 500)
        XCTAssertEqual(ids.count, Set(ids).count)
    }

    func testMatching() {
        func ids(_ wanted: String, mac: Bool = true) -> [String] { SampleState.matching(wanted, mac: mac).map(\.id) }
        XCTAssertEqual(ids("home.nokeys,desk.ready"), ["desk.ready"], "home is for the iPhone only")
        XCTAssertEqual(ids("home.nokeys,desk.ready", mac: false), ["home.nokeys"])
        XCTAssert(ids("card.").allSatisfy { $0.hasPrefix("card.") } && ids("card.").count > 10)
        XCTAssertEqual(ids("nothing."), [])
        // The sample that must fail comes only by its name.
        XCTAssertFalse(ids("").contains(SampleState.badRefusal) || ids("selftest.").contains(SampleState.badRefusal))
        XCTAssertEqual(ids(SampleState.badRefusal), [SampleState.badRefusal])
    }

    func testMissingNamesAStateWithNoSample() {
        XCTAssertEqual(SampleRegistry.missing("selftest.", mac: true), [])
        XCTAssertEqual(SampleRegistry.missing("selftest.panel", mac: false), [], "the panel is for the Mac only")
        let without = SampleState.all.first { s in s.onMac && !SampleRegistry.all.contains { $0.id == s.id } && SampleRegistry.motions(s.id, mac: true).isEmpty }
        if let without { XCTAssert(SampleRegistry.missing(without.id, mac: true).contains(without.id)) }
    }

    /// A change has no still picture. It counts as there, and only the recording gets it.
    func testEveryChangeOfTheMacCanBeRecorded() {
        let listed = SampleState.matching("motion.", mac: true).map(\.id)
        XCTAssertGreaterThan(listed.count, 10)
        XCTAssertEqual(SampleRegistry.motions("motion.", mac: true).map(\.id), listed)
        XCTAssertEqual(SampleRegistry.missing("motion.", mac: true), [])
        XCTAssertTrue(SampleRegistry.matching("motion.", mac: true).isEmpty)
    }

    func testTheClock() {
        XCTAssertEqual(ISO8601DateFormatter().string(from: Sample.now), "2027-01-15T09:41:00Z")
    }

    func testTheButtons() throws {
        let screen = CGRect(x: 0, y: 0, width: 400, height: 800)
        func state(_ a: SampleState.Approve) throws -> SampleState { try XCTUnwrap(SampleState.all.first { $0.approve == a }) }
        func button(_ y: CGFloat = 700, _ h: CGFloat = 44, on: Bool = true) -> [SampleState.Button] {
            [.init(frame: CGRect(x: 10, y: y, width: 100, height: h), enabled: on)]
        }
        func problems(_ a: SampleState.Approve, _ b: [String: [SampleState.Button]]) throws -> [String] {
            try state(a).problems(b, screen: screen, minHeight: 44)
        }
        let approve = SampleState.approveID, deny = SampleState.denyID
        XCTAssertEqual(try problems(.yes, [approve: button(), deny: button()]), [])
        XCTAssertEqual(try problems(.off, [approve: button(on: false), deny: button()]), [])
        XCTAssertEqual(try problems(.no, [deny: button()]), [])
        XCTAssertEqual(try problems(.no, [approve: button(on: false)]), ["shows Approve, and must not"])
        XCTAssertEqual(try problems(.yes, [:]), ["card.deny is missing", "card.approve is missing"])
        XCTAssertEqual(try problems(.off, [approve: button(), deny: button()]), ["card.approve is on, and must be off"])
        XCTAssertEqual(try problems(.off, [approve: button(on: false), deny: button(on: false)]), ["card.deny is off, and must be on"])
        XCTAssertEqual(try problems(.yes, [approve: button(780), deny: button()]), ["card.approve is not completely on the screen"])
        XCTAssertEqual(try problems(.yes, [approve: button(700, 30), deny: button()]), ["card.approve is 30 pt high, and must be 44"])
    }
}
#endif
