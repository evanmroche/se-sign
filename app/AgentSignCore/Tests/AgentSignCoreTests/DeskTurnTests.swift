#if os(macOS)
import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// The card turn when a relay dies, answers that a proxy or a failing relay turns away, and the
/// PIN count while a load still runs.
final class DeskTurnTests: XCTestCase {
    let q = DeskQueueTests()

    override func setUpWithError() throws { try q.setUpWithError() }
    override func tearDown() { q.tearDown() }

    // MARK: The card turn

    /// A relay dies while its requests wait for their cards. Those whose time is over cost no
    /// call, and one that still has time costs one short check.
    func testARelayThatDiesInTheQueueDoesNotHoldTheTurn() async throws {
        let c = try q.relay("c"), dead = try q.relay("dead"), good = try q.relay("good")
        let d = q.desk()
        let hold = DispatchSemaphore(value: 0)
        q.owner.onAsk = { r in if r.title == "first" { hold.wait() }; return .approved }
        q.add("first", to: c, subject: "first")
        d.startPolls()
        try await q.wait("the first card") { self.q.owner.cardCount == 1 }
        for i in 0..<4 { q.add("old\(i)", to: dead, seconds: 2) }
        q.add("live", to: dead, subject: "live", seconds: 30)
        q.add("g", to: good, subject: "g")
        d.startPolls()
        try await q.wait("the fetches") {
            (0..<4).allSatisfy { self.q.calls(dead, "/v1/requests/\(rid("old\($0)"))").count == 1 }
                && self.q.calls(dead, "/v1/requests/\(rid("live"))").count == 1 && self.q.calls(good, "/v1/requests/\(rid("g"))").count == 1
        }
        FakeRelays.locked { dead.script = { _ in .lost(20) } }
        try await Task.sleep(nanoseconds: 2_200_000_000)
        let start = Date()
        hold.signal()
        try await q.wait("the good relay's card") { self.q.owner.titles.contains("g") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
        XCTAssertEqual(q.owner.titles, ["first", "live", "g"])
        for i in 0..<4 { XCTAssertEqual(q.calls(dead, "/v1/requests/\(rid("old\(i)"))").count, 1, "a call for a request that is over") }
    }

    /// The call that closes one card must end before the next card shows, or it closes that one.
    func testALateDismissDoesNotReachTheNextCard() async throws {
        let a = try q.relay("a")
        let d = q.desk()
        let hold = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var during = 0
        q.owner.onDismiss = { [q] in
            Thread.sleep(forTimeInterval: 0.5)
            q.owner.locked { during = max(during, q.owner.cards.count) }
        }
        q.owner.onAsk = { [q] r in
            guard r.title == "one" else { return .approved }
            hold.wait()
            FakeRelays.locked { a.requests[rid("one")]?.state = "expired" }
            q.owner.waitForDismiss(10)
            return .timedOut
        }
        q.add("one", to: a, subject: "one", seconds: 40)
        d.startPolls()
        try await q.wait("the first card") { self.q.owner.cardCount == 1 }
        q.add("two", to: a, subject: "two", seconds: 50)
        d.startPolls()
        try await q.wait("the fetch") { self.q.calls(a, "/v1/requests/\(rid("two"))").count == 1 }
        try await Task.sleep(nanoseconds: 200_000_000)
        hold.signal()
        try await q.wait("the second answer") { self.q.state("two", a) == "approved" }
        XCTAssertEqual(q.owner.titles, ["one", "two"])
        XCTAssertEqual(during, 1, "the next card was up during the dismiss")
    }

    /// The Mac slept: the card's own timeout stood still, its deadline is over, and its relay does
    /// not answer yet. The desk closes the card, so the next one can show.
    func testACardWhoseDeadlinePassedClosesWithoutItsRelay() async throws {
        let a = try q.relay("a"), b = try q.relay("b")
        let d = q.desk()
        nonisolated(unsafe) var held: TimeInterval = 0
        q.owner.onAsk = { [q] r in
            guard r.title == "one" else { return .approved }
            let start = Date()
            q.owner.waitForDismiss(15)
            held = Date().timeIntervalSince(start)
            return .timedOut
        }
        q.add("one", to: a, subject: "one", seconds: 3)
        d.startPolls()
        try await q.wait("the first card") { self.q.owner.cardCount == 1 }
        // Each call to the relay takes longer than the card may.
        FakeRelays.locked { a.script = { _ in .lost(20) } }
        q.add("two", to: b, subject: "two", seconds: 30)
        d.startPolls()
        try await q.wait("the second answer", 12) { self.q.state("two", b) == "approved" }
        XCTAssertEqual(q.owner.titles, ["one", "two"])
        XCTAssertLessThan(held, 6)
        XCTAssertEqual(q.answers(a).count, 0)
    }

    /// The request ends while the card is up, and the owner approves before the card closes. The
    /// desk does not go on to the signature, so a YubiKey does not ask for a touch.
    func testNoSignatureForARequestThatEndedDuringTheCard() async throws {
        let a = try q.relay("a")
        q.add("one", to: a)
        q.owner.onAsk = { [q] _ in
            FakeRelays.locked {
                a.requests[rid("one")]?.state = "failed"
                a.requests[rid("one")]?.result = "denied on iPhone"
            }
            q.owner.waitForDismiss(10)
            return .approved
        }
        let lines = await q.desk().pollOnce()
        XCTAssertEqual(q.signatures, 0)
        XCTAssertEqual(q.owner.locked { q.owner.durationsRead }, 0, "the desk started a signature")
        XCTAssertEqual(q.answers(a).count, 0)
        XCTAssertTrue(lines.contains { $0.hasSuffix(": denied on iPhone") }, "\(lines)")
    }

    // MARK: Answers that are turned away

    /// A proxy answers for a relay that restarts, or the relay has a fault: the same signature
    /// goes out again.
    func testAnAnswerThatAFaultTurnsAwayIsSentAgain() async throws {
        let faults: [FakeRelays.Reply] = [.proxy(502), .proxy(404), .json(500, Data(#"{"error":"disk full"}"#.utf8)),
                                          .json(429, Data(#"{"error":"slow down"}"#.utf8))]
        for (i, fault) in faults.enumerated() {
            let a = try q.relay("r\(i)")
            q.add("one", to: a)
            nonisolated(unsafe) var tries = 0
            FakeRelays.locked { a.script = { c in
                guard c.path.hasSuffix("/answer") else { return nil }
                tries += 1
                return tries == 1 ? fault : nil
            } }
            let lines = await q.desk().pollOnce()
            XCTAssertTrue(lines.contains { $0.hasSuffix(": approved") }, "\(fault): \(lines)")
            XCTAssertEqual(q.state("one", a), "approved")
            let sent = q.answers(a)
            XCTAssertEqual(sent.count, 2)
            XCTAssertEqual(Set(sent.map { c in
                ((try? JSONSerialization.jsonObject(with: c.body)) as? [String: Any])?["signature"] as? String ?? ""
            }).count, 1, "another signature went out")
            XCTAssertEqual(q.signatures, i + 1)
            XCTAssertEqual(q.owner.cardCount, i + 1)
            try q.store.saveRelays([])
        }
    }

    // MARK: Defaults

    /// The desk itself uses the real check of the session, not a stand-in.
    func testTheDeskChecksTheRealSession() {
        let console = DeskPresence.consolePath
        defer { DeskPresence.consolePath = console }
        DeskPresence.consolePath = "/none"
        let d = DeskSigner(store: q.store, agent: AgentClient(socketPath: "/none"), approver: q.owner,
                           transport: q.desk().transport)
        XCTAssertFalse(d.unlockedProbe())
        XCTAssertFalse(d.presenceProbe())
    }

    // MARK: A pairing that could not be stored

    /// The relay removes this device only when relays.json has no record of the relay. An older
    /// record still works, and a file that cannot be read can hold one.
    func testAFailedPairingKeepsAnOlderPairing() async throws {
        let a = try q.relay("a")
        let client = RelayClient(relay: q.store.relays[0], signer: q.desk().transport, session: q.desk().session)
        await q.store.undoPairing(client)
        XCTAssertEqual(FakeRelays.locked { a.calls.count }, 0, "an older pairing was removed")
        try Data("{".utf8).write(to: q.dir.appendingPathComponent("relays.json"))
        await q.store.undoPairing(client)
        XCTAssertEqual(FakeRelays.locked { a.calls.count }, 0)
        try q.store.saveRelays([])
        await q.store.undoPairing(client)
        XCTAssertEqual(FakeRelays.locked { a.calls.map { "\($0.method) \($0.path)" } }, ["DELETE /v1/device"])
    }
}

/// The PIN count while a load still runs, against a real ssh-agent.
final class DeskRunningLoadTests: XCTestCase {
    let p = DeskPINTests()

    override func setUpWithError() throws { try p.setUpWithError() }
    override func tearDown() { p.tearDown() }

    /// Puts the software key into the agent, as a load with the right PIN does.
    private func loadKey() { Self.load(p.q.key, dir: p.q.dir, sock: p.sock) }

    private static func load(_ key: P256.Signing.PrivateKey, dir: URL, sock: String) {
        let file = dir.appendingPathComponent("key.pem")
        try? Data(key.pemRepresentation.utf8).write(to: file)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let add = Process()
        add.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
        add.arguments = ["-q", file.path]
        add.environment = ["SSH_AUTH_SOCK": sock]
        try? add.run()
        add.waitForEnd()
        XCTAssertEqual(add.terminationStatus, 0)
    }

    /// One failure, and a second PIN that still loads: a new request waits for that load. It is
    /// not denied, and the keys stay in the presence report.
    func testARequestDuringTheSecondTryIsNotDenied() async throws {
        let q = p.q
        let a = try q.relay("a")
        let d = p.desk()
        let hold = DispatchSemaphore(value: 0)
        d.loadYubiKey = { [self] pin, _ in
            q.owner.locked { p.loads.append(pin) }
            if pin == "111111" { return "agent refused operation" }
            hold.wait()
            loadKey()
            return nil
        }
        q.owner.onPIN = { [q] _ in .pin(q.owner.pinSteps.count == 1 ? "111111" : "222222") }
        q.add("one", to: a, key: "yk-git")
        d.startPolls()
        try await q.wait("the second load") { q.owner.locked { self.p.loads.count } == 2 }
        XCTAssertFalse(d.pinTries.mayTry, "a third PIN could go out")
        XCTAssertEqual(d.availableKeys(unlocked: true), ["yk-git"])
        q.add("two", to: a, key: "yk-git")
        d.startPolls()
        try await q.wait("the fetch") { q.calls(a, "/v1/requests/\(rid("two"))").count == 1 }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(q.state("two", a), "pending")
        hold.signal()
        try await q.wait("both answers") { q.state("one", a) == "approved" && q.state("two", a) == "approved" }
        XCTAssertEqual(p.loads, ["111111", "222222"])
        XCTAssertEqual(d.pinTries.failed, 0)
    }

    /// The same, with the second load in the window. The request gets its turn during the load:
    /// it asks for no PIN then. After a good load it needs none, and after a failure only Deny is left.
    func testACardWaitsForALoadInTheWindow() async throws {
        let q = p.q
        q.owner.onStuck = { [q] p in
            if p == .pin(.blocked) { return .denied }
            q.owner.waitForDismiss(20)
            return .timedOut
        }
        for good in [true, false] {
            let a = try q.relay("a\(good)")
            let d = p.desk()
            _ = d.pinTries.attempt { "agent refused operation" }
            let hold = DispatchSemaphore(value: 0)
            let started = expectation(description: "load \(good)")
            DispatchQueue.global().async { [key = q.key, dir = q.dir, sock = p.sock] in
                _ = d.pinTries.attempt {
                    started.fulfill()
                    hold.wait()
                    if good { Self.load(key, dir: dir, sock: sock) }
                    return good ? nil : "agent refused operation"
                }
            }
            await fulfillment(of: [started], timeout: 5)
            q.add("one", to: a, key: "yk-git")
            d.startPolls()
            try await q.wait("the fetch") { q.calls(a, "/v1/requests/\(rid("one"))").count == 1 }
            try await Task.sleep(nanoseconds: 300_000_000)
            XCTAssertEqual(q.state("one", a), "pending")
            XCTAssertEqual(d.pinTries.attempt { XCTFail("a third PIN went out"); return nil },
                           YubiKeyLoader.notTried + "another PIN try still runs")
            hold.signal()
            try await q.wait("the answer") { q.state("one", a) == (good ? "approved" : "denied") }
            XCTAssertFalse(q.owner.pinSteps.contains(where: \.hasField), "a card asked for a PIN")
            XCTAssertEqual(p.loads, [])
            // The agent forgets the key for the second round.
            if good {
                let rm = Process()
                rm.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
                rm.arguments = ["-q", "-D"]
                rm.environment = ["SSH_AUTH_SOCK": p.sock]
                try rm.run()
                rm.waitForEnd()
            }
            try q.store.saveRelays([])
        }
    }
}
#endif
