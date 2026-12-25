import Foundation
import UserNotifications
import XCTest
@testable import AgentSignCore

/// What the service extension writes for each push.
final class BannerTests: XCTestCase {
    private let checks = CheckHardeningTests()
    private let push = PushTests()
    private var core: CoreTests { checks.core }

    override func setUpWithError() throws { try push.setUpWithError() }
    override func tearDown() { push.tearDown() }

    // MARK: Texts

    /// A lock screen can cut a title after about 30 characters.
    func testTheActStandsInTheFirst30Characters() throws {
        let fp = try SSHPublicKey(blob: core.hostBlob).fingerprint
        let long = String(repeating: "x", count: 200)
        let forwarded = core.bind(session: checks.session, forwarding: true)
        let tag = "object \(String(repeating: "a", count: 40))\ntype commit\ntag v1.4.0\ntagger Ada <a@x> 1700000000 +0000\n\nNotes\n"
        let cases: [(Review, String)] = [
            (checks.login(user: "deploy", pins: [fp: "web-01"]), "Log in to web-01 as deploy"),
            (checks.login(user: "deploy to db-02", pins: [fp: "web-01"]), "Log in to web-01 with an"),
            (checks.git(checks.commit("\(long)\n")), "Sign commit “xx"),
            (checks.git(tag), "Sign tag “v1.4.0”"),
            (checks.cert(), "Let build-vm log in to your"),
            (checks.login(), "Unknown host: log in as root"),
            (checks.login(pins: ["SHA256:x": "Server"]), "Different key: log in as root"),
            (checks.login(pins: [fp: "web-01"]) { $0.binds = [forwarded] }, "Forwarded agent: web-01"),
            (checks.git(checks.commit("Agent Sign release: 1.4.0\n")), "Release commit “1.4.0”"),
            (checks.login { $0.binds = [] }, "Refused: SSH login"),
        ]
        for (v, start) in cases {
            let b = CardText.banner(v)
            XCTAssertTrue(b.title.prefix(30).hasPrefix(start), b.title)
            XCTAssertFalse(b.quiet, b.title)
            XCTAssertTrue(b.body.hasSuffix("Press and hold to review."), b.body)
        }
    }

    func testTheEndOfARequestIsInItsBanner() {
        func text(_ change: (inout SignRequest) -> Void, asked: String = CoreTests.requestID) -> CardText.Banner {
            var r = core.request(key: "login", data: core.userAuth(session: checks.session, hostbound: core.hostBlob), publicKey: core.loginBlob,
                                 binds: [core.bind(session: checks.session)])
            change(&r)
            return Banners.text(r, asked: asked, relay: core.relay, context: core.context())
        }
        XCTAssertEqual(text { _ in }.title, "Unknown host: log in as root")
        XCTAssertEqual(text { $0.state = "failed"; $0.result = "approved on mac-desk" }.title, "SSH login: approved on mac-desk")
        XCTAssertEqual(text { $0.state = "failed"; $0.result = "denied on mac-desk" }.title, "SSH login: denied on mac-desk")
        XCTAssertEqual(text { $0.state = "expired" }, .init("SSH login: expired", "Nobody answered. Nothing was signed.", quiet: true))
        // The relay answers with another request than the push names.
        XCTAssertEqual(text({ _ in }, asked: "other").title, "Refused: SSH login")
    }

    // MARK: Before the fetch

    func testOnlyAPairedRelayGetsMoreThanAFixedText() {
        let r = core.relay, now = Date(timeIntervalSince1970: 1_000)
        func step(_ o: PushWire.Opened, sealed: Bool = true) -> PushStep { PushStep(o, sealed: sealed, now: now) }
        XCTAssertEqual(step(.request(r, rid: "a", exp: 1_001)), .fetch(r, rid: "a"))
        XCTAssertEqual(step(.request(r, rid: "a", exp: nil)), .fetch(r, rid: "a"))
        XCTAssertEqual(step(.request(r, rid: "a", exp: 1_000)), .show(.over, card: false))
        // Anyone can write the time of an open push, so the relay says how it ended.
        XCTAssertEqual(step(.request(r, rid: "a", exp: 1_000), sealed: false), .fetch(r, rid: "a"))
        XCTAssertEqual(step(.ended(r, rid: "a")), .show(.over, card: false))
        XCTAssertEqual(step(.unknown), .show(.unknownPush, card: false))
        XCTAssertEqual(step(.unknown, sealed: false), .show(.unpaired, card: true))
        XCTAssertEqual(step(.empty, sealed: false), .show(.empty, card: false))
        // A read error is not "Not from a paired relay".
        XCTAssertEqual(step(.unreadable), .keep)
    }

    func testNothingToDoIsQuiet() {
        func written(_ b: CardText.Banner, relay: String? = nil, card: Bool) -> UNMutableNotificationContent {
            let c = UNMutableNotificationContent()
            (c.title, c.sound, c.interruptionLevel, c.categoryIdentifier) = ("Agent Sign", .default, .timeSensitive, Banners.category)
            Banners.write(b, relay: relay, card: card, into: c)
            return c
        }
        var c = written(.unpaired, card: true)
        XCTAssertEqual([c.title, c.subtitle, c.body], ["Not from a paired relay", "", "A push came from a relay that is not paired. Open Agent Sign for help."])
        XCTAssertNil(c.sound)
        XCTAssertEqual(c.interruptionLevel, .passive)
        XCTAssertEqual(c.categoryIdentifier, Banners.category)
        c = written(.unknownPush, card: false)
        XCTAssertNil(c.sound)
        XCTAssertEqual(c.interruptionLevel, .passive)
        XCTAssertEqual(c.categoryIdentifier, "")
        c = written(.timeout(relay: "build-vm"), relay: "build-vm", card: true)
        XCTAssertEqual([c.title, c.subtitle, c.body], ["Request from build-vm", "build-vm", "Press and hold to get the details."])
        XCTAssertNotNil(c.sound)
        XCTAssertEqual(c.interruptionLevel, .timeSensitive)
    }

    // MARK: The fetch

    private func fetch(limit: TimeInterval = 5, _ reply: @escaping (FakeRelay) -> FakeRelay.Reply) async throws -> Banners.Fetched {
        let f = try FakeRelay(device: push.signer.key.publicKey)
        push.fakes.append(f)
        f.handler = { [unowned f] _ in reply(f) }
        return await Banners.fetch(CoreTests.requestID, from: RelayClient(relay: f.relay, signer: push.signer), limit: limit) { [core] in core.context() }
    }

    func testTheSignedAnswerGoesToTheCard() async throws {
        let core = core, checks = checks
        let got = try await fetch { f in
            var r = core.request(key: "login", data: core.userAuth(session: checks.session, hostbound: core.hostBlob), publicKey: core.loginBlob,
                                 binds: [core.bind(session: checks.session)])
            (r.relay, r.rk) = (f.relay.name, f.relay.rk)
            return .json(200, String(decoding: try! JSONEncoder().encode(r), as: UTF8.self))
        }
        XCTAssertEqual(got.banner.title, "Unknown host: log in as root")
        XCTAssertEqual(try got.signed?.request().id, CoreTests.requestID)
    }

    func testARelayThatDoesNotAnswerDelaysTheBannerForAShortTimeOnly() async throws {
        XCTAssertEqual(Banners.fetchLimit, 8)
        let start = Date()
        for reply in [FakeRelay.Reply.silent, .trickle(0.1)] {
            let got = try await fetch(limit: 0.6) { _ in reply }
            XCTAssertEqual(got.banner, .noFetch(relay: "vm"))
            XCTAssertNil(got.signed)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertGreaterThan(Date().timeIntervalSince(start), 1.1)
        // The relay answered: it does not know the request any more.
        let gone = try await fetch { _ in .json(404, #"{"error":"not found"}"#) }
        XCTAssertEqual(gone.banner, .over)
    }
}
