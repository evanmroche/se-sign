#if os(macOS)
import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// What the card shows from Approve to the end, and what the desk never sends.
final class DeskPhaseTests: XCTestCase {
    private let q = DeskQueueTests()
    private var agent: FakeAgent?

    override func setUpWithError() throws { try q.setUpWithError() }
    override func tearDown() {
        agent?.stop()
        q.tearDown()
    }

    private func results() -> [HistoryEntry.Result] {
        q.store.history.entries().compactMap { if case .request(let r) = $0.content { return r.result } else { return nil } }
    }

    /// A desk with the YubiKey key `yk-git`, and an agent that has it.
    private func yubiKeyDesk() throws -> (DeskSigner, FakeAgent) {
        try q.store.saveKeys(q.store.keys.map { .init(name: "yk-git", line: $0.line) })
        let a = try FakeAgent(path: q.dir.path + "/fake.sock", key: q.store.keys[0].blob)
        agent = a
        let from = q.desk()
        let d = DeskSigner(store: q.store, agent: AgentClient(socketPath: a.path), approver: q.owner, transport: from.transport, session: from.session)
        (d.presenceProbe, d.unlockedProbe, d.yubiKeyPlugged, d.pinTries) = ({ true }, { true }, { true }, YubiKeyPINTries())
        (d.watchInterval, d.resendFirst, d.keyCheckEvery, d.askEvery, d.askAtMost) = (50_000_000, 0.02, 0.05, 0.02, 0.1)
        return (d, a)
    }

    func testTheWayOfAnApproval() async throws {
        let h = try q.relay("vm")
        q.add("a", to: h, subject: "Secret subject")
        let d = q.desk(), sign = d.enclaveSign!
        nonisolated(unsafe) var reason = ""
        d.enclaveSign = { reason = $2; return try sign($0, $1, $2, $3) }
        _ = await d.pollOnce()
        XCTAssertEqual(q.owner.phases, [.notReady])
        XCTAssertEqual(q.owner.shown, [.waitingForOwner(.biometry), .sending(.approve), .approved])
        XCTAssertEqual(reason, "sign a commit", "the subject comes from the relay")
        q.owner.onAsk = { _ in .denied }
        q.add("b", to: h)
        _ = await d.pollOnce()
        XCTAssertEqual(q.owner.shown.suffix(2), [.sending(.deny), .denied])
        // The next one like it says so.
        q.add("c", to: h)
        _ = await d.pollOnce()
        XCTAssertEqual(q.owner.asked.map(\.deniedMinutesAgo), [nil, nil, 1])
        XCTAssertEqual(q.owner.asked.map(\.requestNumber), [1, 2, 3])
    }

    func testAKeyWithTheLoginPassword() async throws {
        let h = try q.relay("vm")
        try q.store.saveKeys(q.store.keys.map { .init(name: $0.name, line: $0.line, source: .enclave, protection: .password) })
        q.add("a", to: h)
        _ = await q.desk().pollOnce()
        XCTAssertEqual(q.owner.shown.first, .waitingForOwner(.password))
        XCTAssertEqual(q.owner.asked.first?.signsWith, .password)
    }

    /// The YubiKey blinks on after Cancel, and the owner touches it for something else. That signature
    /// goes nowhere.
    func testASignatureAfterCancelIsNotSent() async throws {
        let h = try q.relay("vm"), (d, a) = try yubiKeyDesk()
        let touch = DispatchSemaphore(value: 0)
        a.onSign = { [q] in touch.wait(); return try? SSHSignature.ecdsaP256Blob(raw: q.key.signature(for: $0).rawRepresentation) }
        q.owner.onAsk = { [q] _ in q.owner.cardCount == 1 ? .approved : { touch.signal(); Thread.sleep(forTimeInterval: 0.3); return .timedOut }() }
        q.owner.onShow = { [q] p in if p == .waitingForOwner(.yubiKey) { q.owner.pressNow(.cancel) } }
        q.add("a", to: h, key: "yk-git")
        _ = await d.pollOnce()
        XCTAssertEqual(q.owner.phases, [.notReady, .notReady], "the full card again")
        XCTAssertEqual(a.signed, 1, "the YubiKey did sign")
        XCTAssertEqual(q.answers(h).count, 0)
        XCTAssertFalse(q.owner.shown.contains(.sending(.approve)))
    }

    /// The agent gives one code for both. A YubiKey that waits for a touch takes its time.
    func testNoTouchAndAForgottenPIN() async throws {
        let h = try q.relay("vm"), (d, a) = try yubiKeyDesk()
        a.onSign = { _ in nil }
        q.owner.onPIN = { _ in .denied }
        q.add("a", to: h, key: "yk-git")
        _ = await d.pollOnce()
        XCTAssertEqual(q.owner.phases, [.notReady, .pin(.reload)])
        XCTAssertEqual(q.owner.asked.last?.notSigned, .noTouch)

        d.shortestTouchWait = 0
        q.add("b", to: h, key: "yk-git")
        _ = await d.pollOnce()
        XCTAssertEqual(q.owner.phases.suffix(2), [.notReady, .signFailed(.noTouch)])
        XCTAssertEqual(results().first, .noTouch)
    }

    /// The card waits for the YubiKey, and goes on when it is there.
    func testTheCardGoesOnWithTheYubiKey() async throws {
        let h = try q.relay("vm"), (d, a) = try yubiKeyDesk()
        nonisolated(unsafe) var plugged = false
        a.hasKey = false
        d.yubiKeyPlugged = { plugged }
        q.owner.onStuck = { [q] _ in plugged = true; q.owner.waitForDismiss(5); return .timedOut }
        q.owner.onPIN = { _ in .pin("123456") }
        d.loadYubiKey = { _, _ in a.hasKey = true; return nil }
        a.onSign = { [q] in try? SSHSignature.ecdsaP256Blob(raw: q.key.signature(for: $0).rawRepresentation) }
        q.add("a", to: h, key: "yk-git")
        _ = await d.pollOnce()
        XCTAssertEqual(q.owner.phases, [.noYubiKey(key: "yk-git"), .pin(.first)])
        XCTAssertEqual(results(), [.approved])
    }

    /// The owner loads the YubiKey in Terminal while the card has only Deny.
    func testTheCardGoesOnAfterALoadByHand() async throws {
        let h = try q.relay("vm"), (d, a) = try yubiKeyDesk()
        a.hasKey = false
        for _ in 0..<2 { _ = d.pinTries.attempt { "agent refused operation" } }
        q.owner.onStuck = { [q] _ in a.hasKey = true; q.owner.waitForDismiss(5); return .timedOut }
        a.onSign = { [q] in try? SSHSignature.ecdsaP256Blob(raw: q.key.signature(for: $0).rawRepresentation) }
        q.add("a", to: h, key: "yk-git")
        _ = await d.pollOnce()
        XCTAssertEqual(q.owner.phases, [.pin(.blocked), .notReady])
        XCTAssertEqual(results(), [.approved])
    }

    func testTheRelayChangesTheRequest() async throws {
        let h = try q.relay("vm")
        q.add("a", to: h)
        q.owner.onAsk = { [q] _ in
            FakeRelays.locked { h.requests[rid("a")]?.remote = "https://github.com/example/other" }
            q.owner.waitForDismiss(5)
            return .timedOut
        }
        q.owner.onStuck = { _ in .denied }
        _ = await q.desk().pollOnce()
        XCTAssertEqual(q.owner.phases, [.notReady, .changed])
        XCTAssertEqual(q.signatures, 0)
        XCTAssertEqual(results(), [.refused])
        XCTAssertEqual(q.state("a", h), "denied")
    }

    /// The relay says no to a signature. The request is still open, so the card says why.
    func testASignatureThatTheRelayDoesNotTake() async throws {
        let h = try q.relay("vm")
        q.add("a", to: h)
        nonisolated(unsafe) var tries = 0
        FakeRelays.locked { h.script = { c in
            guard c.path.hasSuffix("/answer") else { return nil }
            tries += 1
            return tries == 1 ? .json(400, Data(#"{"error":"bad signature"}"#.utf8)) : nil
        } }
        q.owner.onFailure = { _ in .approved }
        _ = await q.desk().pollOnce()
        XCTAssertEqual(q.owner.phases, [.notReady, .signFailed(.notAccepted)])
        XCTAssertEqual(q.signatures, 2)
        XCTAssertEqual(results(), [.approved])
    }

    /// The time is over here. Only the relay says how the request ended.
    func testTheEndOfTheTime() async throws {
        let h = try q.relay("vm")
        for (state, result, phase, entry) in [
            ("failed", "approved on iphone", RequestPhase.elsewhere(.approve, on: "iphone"), HistoryEntry.Result.approvedOn("iphone")),
            ("expired", "no answer in time", .expired, .noAnswer),
            ("pending", nil, .timeUp(gaveUp: true), .noAnswer),
        ] as [(String, String?, RequestPhase, HistoryEntry.Result)] {
            q.add(state, to: h)
            q.owner.onAsk = { _ in .timedOut }
            q.owner.onShow = { p in
                guard p == .timeUp(gaveUp: false) else { return }
                FakeRelays.locked { (h.requests[rid(state)]!.state, h.requests[rid(state)]!.result) = (state, result) }
            }
            _ = await q.desk().pollOnce()
            XCTAssertEqual(q.owner.shown.last, phase)
            XCTAssertEqual(results().first, entry)
            FakeRelays.locked { h.requests = [:] }
        }
        // No answer at all.
        q.add("lost", to: h)
        q.owner.onShow = { p in if p == .timeUp(gaveUp: false) { FakeRelays.locked { h.script = { _ in .lost(0) } } } }
        _ = await q.desk().pollOnce()
        XCTAssertEqual(results().first, .notKnown)
        XCTAssertEqual(q.answers(h).count, 0)
    }

    func testASignatureWithNoReply() async throws {
        let h = try q.relay("vm")
        FakeRelays.locked { h.script = { c in c.path.hasSuffix("/answer") ? .lost(0) : nil } }
        let d = q.desk()
        q.add("a", to: h, seconds: 3)
        _ = await d.pollOnce()
        XCTAssertEqual(q.owner.shown.suffix(3), [.sending(.approve), .notConfirmed(timeOver: false), .notConfirmed(timeOver: true)])
        q.owner.onAsk = { _ in .denied }
        q.add("b", to: h, seconds: 3)
        _ = await d.pollOnce()
        XCTAssertEqual(q.owner.shown.suffix(3), [.sending(.deny), .denyNotSent, .timeUp(gaveUp: true)])
    }

    /// What the menu and the window show.
    func testTheRequestsThatWait() async throws {
        let h = try q.relay("vm"), d = q.desk(), hold = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var lists: [[DeskWaiting]] = []
        d.onWaiting = { l in self.q.owner.locked { lists.append(l) } }
        q.owner.onAsk = { _ in hold.wait(); return .approved }
        q.add("a", to: h, subject: "first", seconds: 50)
        d.startPolls()
        try await q.wait("the card") { self.q.owner.cardCount == 1 }
        q.add("b", to: h, subject: "second", seconds: 20)
        q.add("c", to: h, subject: "third", seconds: 30)
        d.startPolls()
        try await q.wait("all three") { self.q.owner.locked { lists.last?.count } == 3 }
        XCTAssertEqual(q.owner.locked { lists.last!.map(\.act) }, ["Sign commit “first”", "Sign commit “second”", "Sign commit “third”"], "the open one first")
        XCTAssertEqual(q.owner.locked { q.owner.othersWaiting.last }, 2)
        for _ in 0..<3 { hold.signal() }
        try await q.wait("the end") { self.q.owner.locked { lists.last } == [] }
    }

    func testThePINTexts() {
        let no = YubiKeyLoader.notTried
        XCTAssertEqual(YubiKeyLoader.step(after: "ssh-add timed out"), .wrong)
        XCTAssertEqual(YubiKeyLoader.step(after: no + "a YubiKey PIN has 6 to 8 characters"), .notAPIN)
        XCTAssertEqual(YubiKeyLoader.step(after: no + "no PKCS#11 library at /x/y"), .noLibrary(path: "/x/y"))
        XCTAssertEqual(YubiKeyLoader.step(after: no + "the ssh-agent does not answer"), .agentUnreachable)
        XCTAssertEqual(YubiKeyLoader.step(after: no + "Error connecting to agent: No such file"), .agentUnreachable)
        XCTAssertEqual(YubiKeyLoader.step(after: no + "another PIN try still runs"), .stillRunning)
        XCTAssertEqual(YubiKeyLoader.step(after: no + YubiKeyPINTries.limitText), .blocked)
    }
}

/// An ssh-agent with one key, whose YubiKey does what the test says.
private final class FakeAgent: @unchecked Sendable {
    let path: String
    private let key: Data, fd: Int32, lock = NSLock()
    private var _hasKey = true, _signed = 0
    var hasKey: Bool {
        get { lock.withLock { _hasKey } }
        set { lock.withLock { _hasKey = newValue } }
    }
    var signed: Int { lock.withLock { _signed } }
    /// The signature blob, or nil for "agent refused operation".
    var onSign: (Data) -> Data? = { _ in nil }

    init(path: String, key: Data) throws {
        (self.path, self.key) = (path, key)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in for (i, b) in path.utf8.enumerated() { buf[i] = b } }
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard ok == 0, listen(fd, 16) == 0 else { throw KeyError("no socket") }
        Thread.detachNewThread { [self] in
            while case let c = accept(fd, nil, nil), c >= 0 { Thread.detachNewThread { self.serve(c) } }
        }
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }

    private func serve(_ c: Int32) {
        defer { close(c) }
        func read(_ n: Int) -> Data? {
            var d = Data()
            while d.count < n {
                var buf = [UInt8](repeating: 0, count: n - d.count)
                let got = Darwin.read(c, &buf, buf.count)
                guard got > 0 else { return nil }
                d += buf[0..<got]
            }
            return d
        }
        guard let head = read(4), let body = read(head.reduce(0) { $0 << 8 | Int($1) }) else { return }
        var w = SSHWriter()
        if body.first == 11 {
            w.byte(12)
            w.uint32(hasKey ? 1 : 0)
            if hasKey { w.string(key); w.string("yk") }
        } else {
            var r = SSHReader(body)
            _ = try? r.byte()
            _ = try? r.string()
            if let data = try? r.string(), let s = onSign(data) {
                lock.withLock { _signed += 1 }
                w.byte(14)
                w.string(s)
            } else {
                w.byte(5)
            }
        }
        var frame = SSHWriter()
        frame.string(w.data)
        _ = frame.data.withUnsafeBytes { write(c, $0.baseAddress!, $0.count) }
    }
}
#endif
