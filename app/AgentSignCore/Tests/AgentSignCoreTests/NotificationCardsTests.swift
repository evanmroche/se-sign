import Foundation
import XCTest
@testable import AgentSignCore

/// Two requests in one notification: the second one waits for the first.
@MainActor
final class NotificationCardsTests: XCTestCase {
    private var worlds: [String: RequestControllerTests.World] = [:]
    private var made: [String: RequestController] = [:]
    private var removed: [String] = []
    private var closes = 0
    private var now = Date(timeIntervalSince1970: 1_000)
    private let relay = CoreTests().relay

    private lazy var cards = NotificationCards(make: { [unowned self] i in
        let w = RequestControllerTests.World()
        w.trustHost()
        w.reply = .success(w.login())
        worlds[i.rid] = w
        let c = w.controller()
        made[i.rid] = c
        return c
    }, removeBanner: { [unowned self] in removed.append($0) }, close: { [unowned self] in closes += 1 }, now: { [unowned self] in now })

    override func tearDown() async throws { worlds.values.forEach { $0.stopped = true } }

    private func add(_ rid: String, exp: Int? = nil) { cards.add(.init(notification: "n-\(rid)", relay: relay, rid: rid, exp: exp)) }

    /// The owner denies, and the card closes after its result.
    private func deny(_ rid: String) async throws {
        let w = try XCTUnwrap(worlds[rid]), c = try XCTUnwrap(made[rid])
        c.appeared()
        await w.pass(1.4)
        w.answerReply = .success(w.ended("denied"))
        c.perform(.deny)
        await w.pass(1)
        XCTAssertEqual(c.phase, .denied)
        await w.pass(4)
    }

    func testANewRequestWaitsForTheOpenOne() async throws {
        add("a")
        await worlds["a"]?.pass(1.4)
        add("b")
        XCTAssertTrue(cards.current === made["a"], "the second push took the place of the first")
        XCTAssertNil(made["b"])
        XCTAssertEqual(made["a"]?.card.footer.right, "1 more waiting")
        add("c")
        XCTAssertEqual(made["a"]?.waiting, 2)

        try await deny("a")
        XCTAssertTrue(cards.current === made["b"])
        XCTAssertEqual(made["b"]?.waiting, 1)
        XCTAssertEqual(removed, ["n-a"])
        XCTAssertEqual(closes, 0, "a request still waits")

        // Something late of the first card does not close the second one.
        made["a"]?.onFinished?()
        XCTAssertTrue(cards.current === made["b"])
        XCTAssertEqual(removed, ["n-a"])

        try await deny("b")
        try await deny("c")
        XCTAssertEqual(removed, ["n-a", "n-b", "n-c"])
        XCTAssertEqual(closes, 1)
    }

    func testTheSamePushTwiceIsOneRequest() {
        add("a")
        add("a")
        add("b")
        add("b")
        XCTAssertEqual(made["a"]?.waiting, 1)
    }

    func testARequestThatEndedInTheQueueDoesNotShow() async throws {
        add("a", exp: 1_050)
        add("b", exp: 1_010)
        XCTAssertEqual(made["a"]?.waiting, 1)
        now += 10
        add("c", exp: 1_005)
        XCTAssertEqual(made["a"]?.waiting, 0)
        try await deny("a")
        XCTAssertNil(made["b"])
        XCTAssertEqual(closes, 1)
        // The notification can still be open for a moment.
        add("d")
        XCTAssertTrue(cards.current === made["d"])
    }
}
