#if os(macOS)
import CryptoKit
import Foundation
import LocalAuthentication
import XCTest
@testable import AgentSignCore

/// A valid request ID (16 bytes as b64url) that starts with a short name, so a test can use the name.
func rid(_ name: String) -> String { name + String(repeating: "A", count: 22 - name.count) }

/// Relays that the test scripts, behind one URLSession. Each host is one relay with its own key.
final class FakeRelays: URLProtocol {
    enum Reply {
        case json(Int, Data)
        /// The packets are lost: the call fails after this time.
        case lost(TimeInterval)
        /// A proxy in front of the relay answers: no relay signature.
        case proxy(Int)
    }
    struct Call { var method: String; var path: String; var body: Data; var time = Date() }

    final class Host {
        let key = Curve25519.Signing.PrivateKey()
        var requests: [String: SignRequest] = [:]
        var calls: [Call] = []
        /// Runs first, under the lock. nil: the normal relay behaviour.
        var script: ((Call) -> Reply?)?
    }

    static let lock = NSLock()
    nonisolated(unsafe) static var hosts: [String: Host] = [:]

    static func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    /// What a relay answers: the request list, one request, and answers that end a request.
    static func reply(_ h: Host, _ c: Call) -> Reply {
        if let r = h.script?(c) { return r }
        let enc = JSONEncoder()
        struct List: Encodable { var requests: [SignRequest] }
        let parts = c.path.split(separator: "/").map(String.init)
        if c.method == "GET", parts == ["v1", "requests"] {
            let open = h.requests.values.filter { $0.state == "pending" }.sorted { $0.id < $1.id }
            return .json(200, try! enc.encode(List(requests: open)))
        }
        if parts.count >= 3, parts[1] == "requests" {
            guard var r = h.requests[parts[2]] else { return .json(404, Data(#"{"error":"not found"}"#.utf8)) }
            if c.method == "GET" { return .json(200, try! enc.encode(r)) }
            guard r.state == "pending" else { return .json(409, try! enc.encode(r)) }
            r.state = approves(c) ? "approved" : "denied"
            h.requests[r.id] = r
            return .json(200, try! enc.encode(r))
        }
        // The relay names the keys that it took.
        if c.path == "/v1/keys", let b = (try? JSONSerialization.jsonObject(with: c.body)) as? [String: [String: String]] {
            let took: [String: Any] = ["ok": true, "keys": (b["keys"] ?? [:]).keys.sorted()]
            return .json(200, try! JSONSerialization.data(withJSONObject: took))
        }
        return .json(200, Data(#"{"ok":true}"#.utf8))
    }

    static func approves(_ c: Call) -> Bool {
        ((try? JSONSerialization.jsonObject(with: c.body)) as? [String: Any])?["approve"] as? Bool ?? false
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    /// URLSession has ended this call. A late reply to it is an error.
    private var stopped = false
    override func stopLoading() { Self.locked { stopped = true } }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        // macOS gives a URLProtocol the body as a stream.
        if body.isEmpty, let s = request.httpBodyStream {
            s.open()
            var buf = [UInt8](repeating: 0, count: 65536)
            while case let n = s.read(&buf, maxLength: buf.count), n > 0 { body.append(contentsOf: buf[0..<n]) }
            s.close()
        }
        let path = request.url?.path ?? ""
        let call = Call(method: request.httpMethod ?? "GET", path: path, body: body)
        let answer: (Reply, Curve25519.Signing.PrivateKey)? = Self.locked {
            guard let h = Self.hosts[request.url?.host ?? ""] else { return nil }
            h.calls.append(call)
            return (Self.reply(h, call), h.key)
        }
        // A poll that a test before this one left behind.
        guard let (reply, key) = answer else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        switch reply {
        case .lost(let after):
            DispatchQueue.global().asyncAfter(deadline: .now() + after) {
                if Self.locked({ self.stopped }) { return }
                self.client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            }
        case .proxy(let status):
            let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("Bad Gateway".utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .json(let status, let data):
            let sig = try! key.signature(for: Data("agent-sign-relay-v1\n\(path)\n".utf8) + data)
            let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                       headerFields: ["Agent-Sign-Signature": sig.base64EncodedString()])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

/// An owner that the test scripts. Counts cards that are up at the same time.
final class ScriptedOwner: DeskApprover, @unchecked Sendable {
    private let lock = NSLock()
    private var up = 0
    private(set) var mostUp = 0
    /// Each question, but not those with a PIN field.
    private(set) var cards: [Review] = []
    private(set) var asked: [DeskCard] = []
    /// Each phase that showed after an answer.
    private(set) var shown: [RequestPhase] = []
    private(set) var timeouts: [TimeInterval] = []
    private(set) var pinSteps: [PINStep] = []
    private(set) var dismissals = 0
    private(set) var othersWaiting: [Int] = []
    private var closed = DispatchSemaphore(value: 0)
    private var press: (CardModel.Button.Action) -> Void = { _ in }
    /// Runs while the card is up. Default: approve.
    var onAsk: (Review) -> DeskAnswer = { _ in .approved }
    var onPIN: (PINStep) -> DeskAnswer = { _ in .timedOut }
    /// A card with nothing but Deny. Default: the owner does nothing.
    lazy var onStuck: (RequestPhase) -> DeskAnswer = { [unowned self] _ in waitForDismiss(20); return .timedOut }
    /// A signature failed. Default: the owner does nothing.
    var onFailure: (SignTrouble) -> DeskAnswer = { _ in .timedOut }
    /// Runs when a phase after an answer shows.
    var onShow: (RequestPhase) -> Void = { _ in }

    func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    /// Keeps the card up until dismiss() or the time is over.
    func waitForDismiss(_ t: TimeInterval) { _ = locked { closed }.wait(timeout: .now() + t) }

    func ask(_ card: DeskCard) -> DeskAnswer {
        locked {
            up += 1; mostUp = max(mostUp, up); closed = DispatchSemaphore(value: 0)
            asked.append(card)
            if case .pin(let s) = card.phase { pinSteps.append(s) } else { cards.append(card.review); timeouts.append(card.deadline.timeIntervalSinceNow) }
        }
        defer { locked { up -= 1 } }
        switch card.phase {
        case .pin(let s) where s.hasField: return onPIN(s)
        case .refused, .changed, .noYubiKey, .pin: return onStuck(card.phase)
        case .signFailed(let t): return onFailure(t)
        default: return onAsk(card.review)
        }
    }
    func show(_ card: DeskCard, press: @escaping (CardModel.Button.Action) -> Void) {
        locked { shown.append(card.phase); self.press = press }
        onShow(card.phase)
    }
    /// A button of the small panel.
    func pressNow(_ a: CardModel.Button.Action) { locked { press }(a) }
    func othersWait(_ count: Int) { locked { othersWaiting.append(count) } }
    /// The desk reads the picked time just before it signs.
    private(set) var durationsRead = 0
    func pickedDuration() -> Int? { locked { durationsRead += 1 }; return nil }
    /// Runs at the end of dismiss(), after the card closed.
    var onDismiss: () -> Void = {}
    func dismiss() {
        locked { dismissals += 1; _ = closed.signal() }
        onDismiss()
    }
    /// What the sheet "Trust this host key" on the card does.
    func trustNow(_ name: String) { _ = try? locked({ asked.last?.trust })?(name) }
    var trustOffered: [Bool] { locked { asked.map { $0.trust != nil } } }
    var cardCount: Int { locked { cards.count } }
    var titles: [String] { locked { cards.map(\.title) } }
    var phases: [RequestPhase] { locked { asked.map(\.phase) } }
}

/// The desk's polls, card queue, and answers, against scripted relays.
final class DeskQueueTests: XCTestCase {
    var dir = URL(fileURLWithPath: "/tmp")
    var store: DeskStore!
    let key = P256.Signing.PrivateKey()
    let owner = ScriptedOwner()
    var signatures = 0
    let counter = NSLock()

    override func setUpWithError() throws {
        FakeRelays.locked { FakeRelays.hosts = [:] }
        RelayClient.resetRoutes()
        dir = URL(fileURLWithPath: "/tmp/sdq-\(UUID().uuidString.prefix(6))")
        store = DeskStore(dir: dir)
        let blob = SSHSignature.p256PublicKeyBlob(x963: key.publicKey.x963Representation)
        let line = try SSHPublicKey(blob: blob).line(comment: "test")
        try store.saveKeys([.init(name: "mac-git", line: line, source: .enclave)])
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// Pairs the desk with a scripted relay.
    @discardableResult
    func relay(_ name: String) throws -> FakeRelays.Host {
        let h = FakeRelays.Host()
        FakeRelays.locked { FakeRelays.hosts["\(name).test"] = h }
        try store.saveRelays(store.relays + [Relay(name: name, url: URL(string: "https://\(name).test")!,
                                                   key: h.key.publicKey.rawRepresentation.base64URL)])
        return h
    }

    func desk() -> DeskSigner {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [FakeRelays.self]
        c.httpMaximumConnectionsPerHost = 64
        let d = DeskSigner(store: store, agent: AgentClient(socketPath: dir.path + "/none.sock"), approver: owner,
                           transport: SoftwareTransport(key: P256.Signing.PrivateKey()), session: URLSession(configuration: c))
        d.presenceProbe = { true }
        d.unlockedProbe = { true }
        d.yubiKeyPlugged = { false }
        d.pinTries = YubiKeyPINTries()
        d.watchInterval = 50_000_000
        d.resendFirst = 0.02
        d.keyCheckEvery = 0.05
        d.askEvery = 0.02
        d.askAtMost = 0.1
        d.enclaveSign = { [self] _, data, _, _ in
            counter.lock(); signatures += 1; counter.unlock()
            return SSHSignature.ecdsaP256Blob(raw: try key.signature(for: data).rawRepresentation)
        }
        return d
    }

    /// A pending git signature request on `h`.
    func add(_ id: String, to h: FakeRelays.Host, subject: String = "Fix it", seconds: Int = 60, age: Int = 0,
             key name: String = "mac-git", others: [String]? = nil, broken: Bool = false) {
        let payload = Data("tree \(String(repeating: "1", count: 40))\nauthor A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\n\(subject)\n".utf8)
        var w = SSHWriter()
        w.string("git"); w.string(""); w.string("sha512")
        w.string(Data(SHA512.hash(data: broken ? Data("other".utf8) : payload)))
        let now = Int(Date().timeIntervalSince1970) - age
        var r = SignRequest(id: rid(id), relay: "x", rk: Relay.rk(for: h.key.publicKey.rawRepresentation), state: "pending",
                            created: now, expires: now + seconds, key: name,
                            publicKey: SSHSignature.p256PublicKeyBlob(x963: key.publicKey.x963Representation).base64EncodedString(),
                            data: (Data("SSHSIG".utf8) + w.data).base64EncodedString())
        r.payload = payload.base64EncodedString()
        r.others = others
        FakeRelays.locked { h.requests[rid(id)] = r }
    }

    func state(_ id: String, _ h: FakeRelays.Host) -> String? { FakeRelays.locked { h.requests[rid(id)]?.state } }
    func answers(_ h: FakeRelays.Host) -> [FakeRelays.Call] { FakeRelays.locked { h.calls.filter { $0.path.hasSuffix("/answer") } } }
    func calls(_ h: FakeRelays.Host, _ path: String) -> [FakeRelays.Call] { FakeRelays.locked { h.calls.filter { $0.path == path } } }

    func wait(_ what: String, _ seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line, until ok: () -> Bool) async throws {
        let end = Date().addingTimeInterval(seconds)
        while !ok() {
            guard Date() < end else { return XCTFail("timed out: \(what)", file: file, line: line) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: Polls

    /// A relay that drops every packet holds up only itself: one lost call, then a pause.
    func testADeadRelayDoesNotHoldUpAnother() async throws {
        let dead = try relay("dead"), good = try relay("good")
        FakeRelays.locked { dead.script = { _ in .lost(1.5) } }
        let d = desk()
        let start = Date()
        while Date().timeIntervalSince(start) < 2 {
            d.startPolls()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertGreaterThan(calls(good, "/v1/requests").count, 10)
        XCTAssertEqual(calls(dead, "/v1/presence").count, 1)
        XCTAssertEqual(calls(dead, "/v1/requests").count, 0, "waited for a second timeout")
        let r = d.takeResults().reachable
        XCTAssertEqual(r[store.relays[0].rk], false)
        XCTAssertEqual(r[store.relays[1].rk], true)
    }

    /// A relay that stays off gives one log line, one more for each new reason, a reminder, and
    /// one line when it is back.
    func testAFailingRelayDoesNotFillTheLog() async throws {
        let h = try relay("off")
        FakeRelays.locked { h.script = { _ in .lost(0) } }
        let d = desk()
        d.unreachableFirst = 0
        d.unreachableMax = 0
        var lines: [String] = []
        for _ in 0..<5 { lines += await d.pollOnce() }
        XCTAssertEqual(lines.count, 1, "\(lines)")
        XCTAssertEqual(d.takeResults().reachable.values.first, false)
        FakeRelays.locked { h.script = { $0.path == "/v1/requests" ? .proxy(502) : nil } }
        lines = []
        for _ in 0..<5 { lines += await d.pollOnce() }
        XCTAssertEqual(lines.filter { $0.contains("HTTP 502") }.count, 1, "\(lines)")
        d.pollErrorEvery = 0
        lines = await d.pollOnce()
        XCTAssertEqual(lines.filter { $0.contains("HTTP 502") }.count, 1, "\(lines)")
        FakeRelays.locked { h.script = nil }
        lines = []
        for _ in 0..<3 { lines += await d.pollOnce() }
        XCTAssertEqual(lines, ["off: the relay answers again"])
    }

    /// While a card is up: polls and presence go on, and so does a denial that needs no card.
    func testAnOpenCardHoldsUpNoPollPresenceOrDenial() async throws {
        let a = try relay("a"), b = try relay("b")
        add("one", to: a)
        owner.onAsk = { [owner] _ in owner.waitForDismiss(20); return .timedOut }
        let d = desk()
        d.startPolls()
        try await wait("the card") { self.owner.cardCount == 1 }
        let before = calls(a, "/v1/requests").count
        d.presenceProbe = { false }
        for id in ["bad", "worse"] { add(id, to: b, broken: true) }
        for _ in 0..<20 {
            d.startPolls()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(answers(b).count, 1, "one waits for its card")
        XCTAssertGreaterThan(calls(a, "/v1/requests").count, before + 5)
        for h in [a, b] {
            XCTAssertTrue(calls(h, "/v1/presence").contains { String(decoding: $0.body, as: UTF8.self).contains("\"active\":false") })
        }
        XCTAssertEqual(state("one", a), "pending")
        XCTAssertEqual(owner.cardCount, 1, "the same request got two cards")
        owner.dismiss()
    }

    /// One card at a time. The request that expires first goes first, and one that ended while it
    /// waited gets no card.
    func testCardsShowOneAtATimeByExpiry() async throws {
        let a = try relay("a"), b = try relay("b")
        add("first", to: a, subject: "first")
        let d = desk()
        let hold = DispatchSemaphore(value: 0)
        owner.onAsk = { r in if r.title == "first" { hold.wait() }; return .approved }
        d.startPolls()
        try await wait("the first card") { self.owner.cardCount == 1 }
        add("late", to: b, subject: "late", seconds: 50)
        add("soon", to: b, subject: "soon", seconds: 20)
        add("gone", to: b, subject: "gone", seconds: 30)
        d.startPolls()
        try await wait("the fetches") { ["late", "soon", "gone"].allSatisfy { self.calls(b, "/v1/requests/\(rid($0))").count == 1 } }
        try await Task.sleep(nanoseconds: 200_000_000)
        FakeRelays.locked { b.requests[rid("gone")]?.state = "expired" }
        hold.signal()
        try await wait("the others") { self.state("late", b) == "approved" }
        XCTAssertEqual(owner.titles, ["first", "soon", "late"])
        XCTAssertEqual(owner.mostUp, 1)
    }

    /// A relay that keeps sending bad requests gets one card a minute. The others are denied at once,
    /// and the history counts them all. The desk does not answer the one on the card by itself.
    func testRefusedRequestsGetOneCardAMinute() async throws {
        let a = try relay("a"), b = try relay("b")
        for i in 0..<5 { add("bad\(i)", to: a, broken: true) }
        let d = desk()
        let hold = DispatchSemaphore(value: 0)
        owner.onStuck = { _ in hold.wait(); return .denied }
        d.startPolls()
        try await wait("the four others") { self.answers(a).count == 4 }
        XCTAssertEqual(owner.phases, [.refused])
        XCTAssertEqual(owner.asked[0].review.refusal, .payloadMismatch)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(answers(a).count, 4, "the desk denied the one on the card")
        // Another relay has its own minute.
        add("bad", to: b, broken: true)
        d.startPolls()
        hold.signal()
        try await wait("the card of the other relay") { self.owner.phases == [.refused, .refused] }
        hold.signal()
        try await wait("all denials") { self.answers(a).count == 5 && self.answers(b).count == 1 }
        var lines: [String] = []
        try await wait("the log") {
            lines += d.takeResults().events.map(\.line)
            return lines.filter { $0.contains("refused (Payload does not match)") }.count == 6
        }
        let counts = store.history.entries().compactMap { e -> [String: Int]? in
            if case .request(let r) = e.content, r.result == .refused { return [r.relay: r.count ?? 1] } else { return nil }
        }
        XCTAssertEqual(counts.reduce(into: [:]) { $0.merge($1) { $0 + $1 } }, ["a": 5, "b": 1])
    }

    /// Nobody answers the card of a refused request: the desk posts nothing.
    func testARefusedRequestWithNoAnswerPostsNothing() async throws {
        let a = try relay("a")
        add("bad", to: a, broken: true)
        owner.onStuck = { _ in .timedOut }
        _ = await desk().pollOnce()
        XCTAssertEqual(answers(a).count, 0)
        XCTAssertEqual(state("bad", a), "pending")
    }

    /// Whatever the panel says, a refused request gets no signature.
    func testARefusedRequestCannotBeApproved() async throws {
        let a = try relay("a")
        add("bad", to: a, broken: true)
        owner.onStuck = { _ in .approved }
        _ = await desk().pollOnce()
        XCTAssertEqual(signatures, 0)
        XCTAssertEqual(answers(a).count, 0)
    }

    /// Good requests come before a refused one, so bad ones do not hold them up.
    func testARefusedRequestWaitsForTheGoodOnes() async throws {
        let a = try relay("a")
        add("first", to: a, subject: "first")
        let d = desk(), hold = DispatchSemaphore(value: 0)
        owner.onAsk = { r in if r.title == "first" { hold.wait() }; return .approved }
        owner.onStuck = { _ in .denied }
        d.startPolls()
        try await wait("the first card") { self.owner.cardCount == 1 }
        add("bad", to: a, seconds: 20, broken: true)
        add("good", to: a, subject: "good", seconds: 50)
        d.startPolls()
        try await wait("both wait") { self.owner.locked { self.owner.othersWaiting.last } == 2 }
        hold.signal()
        try await wait("the end") { self.state("bad", a) == "denied" }
        XCTAssertEqual(owner.phases, [.notReady, .notReady, .refused])
    }

    /// The desk works on nothing while an update holds the gate, and holds it from the first look
    /// at a request to its answer.
    func testTheGateCoversCardsAndAnswers() async throws {
        let a = try relay("a")
        add("one", to: a)
        let gate = NSLock()
        nonisolated(unsafe) var open = false, busy = 0, whileAsked = 0
        let d = desk()
        d.gate = ({ gate.lock(); defer { gate.unlock() }; if open { busy += 1 }; return open },
                  { gate.lock(); busy -= 1; gate.unlock() })
        _ = await d.pollOnce()
        XCTAssertEqual(FakeRelays.locked { a.calls.count }, 0, "polled during an update")
        gate.withLock { open = true }
        owner.onAsk = { _ in gate.withLock { whileAsked = busy }; return .approved }
        _ = await d.pollOnce()
        XCTAssertEqual(whileAsked, 1)
        XCTAssertEqual(gate.withLock { busy }, 0)
        XCTAssertEqual(state("one", a), "approved")

        // The update starts between the poll and the card: no card now, and one after it.
        add("two", to: a)
        FakeRelays.locked { a.script = { c in if c.path == "/v1/requests" { gate.withLock { open = false } }; return nil } }
        _ = await d.pollOnce()
        XCTAssertEqual(owner.cardCount, 1)
        gate.withLock { open = true }
        FakeRelays.locked { a.script = nil }
        _ = await d.pollOnce()
        XCTAssertEqual(state("two", a), "approved")
    }

    /// A relay that refuses the presence report still gets its polls, and the log one line.
    func testARefusedPresenceReportIsNotSentOnEveryPoll() async throws {
        let a = try relay("a")
        FakeRelays.locked { a.script = { $0.path == "/v1/presence" ? .json(400, Data(#"{"error":"unknown key name"}"#.utf8)) : nil } }
        add("one", to: a)
        let d = desk()
        var lines: [String] = []
        for _ in 0..<4 { lines += await d.pollOnce() }
        XCTAssertEqual(lines.filter { $0.contains("presence not sent") }.count, 1, "\(lines)")
        XCTAssertEqual(calls(a, "/v1/presence").count, 1)
        XCTAssertEqual(state("one", a), "approved")
    }

    // MARK: Lost packets

    func testAFailedFetchIsTriedAgain() async throws {
        let a = try relay("a")
        add("one", to: a)
        nonisolated(unsafe) var left = 2
        FakeRelays.locked { a.script = { c in
            guard c.path == "/v1/requests/\(rid("one"))", left > 0 else { return nil }
            left -= 1
            return .lost(0)
        } }
        let d = desk()
        var lines: [String] = []
        for _ in 0..<4 { lines += await d.pollOnce() }
        XCTAssertEqual(state("one", a), "approved")
        XCTAssertEqual(owner.cardCount, 1)
        XCTAssertEqual(lines.filter { $0.contains("fetch failed") }.count, 1, "\(lines)")
    }

    /// The same signature goes out again until the relay takes it. The relay took it on the
    /// second try, but the reply was lost: the 409 then counts as done.
    func testALostAnswerIsSentAgain() async throws {
        let a = try relay("a")
        add("one", to: a)
        nonisolated(unsafe) var tries = 0
        FakeRelays.locked { a.script = { c in
            guard c.path.hasSuffix("/answer") else { return nil }
            tries += 1
            if tries == 2 {
                a.requests[rid("one")]?.state = "approved"
                a.requests[rid("one")]?.result = "c2ln"
            }
            return tries <= 2 ? .lost(0) : nil
        } }
        let lines = await desk().pollOnce()
        XCTAssertTrue(lines.contains { $0.hasSuffix(": approved") }, "\(lines)")
        XCTAssertEqual(answers(a).count, 3)
        XCTAssertEqual(Set(answers(a).map { c in
            ((try? JSONSerialization.jsonObject(with: c.body)) as? [String: Any])?["signature"] as? String ?? ""
        }).count, 1, "another signature went out")
        XCTAssertEqual(signatures, 1)
        XCTAssertEqual(owner.cardCount, 1)
    }

    func testALostDenialIsSentAgain() async throws {
        let a = try relay("a")
        add("one", to: a, others: ["iPhone"])
        nonisolated(unsafe) var tries = 0
        FakeRelays.locked { a.script = { c in
            guard c.path.hasSuffix("/answer") else { return nil }
            tries += 1
            return tries == 1 ? .lost(0) : nil
        } }
        owner.onAsk = { _ in .denied }
        let lines = await desk().pollOnce()
        XCTAssertEqual(state("one", a), "denied")
        XCTAssertTrue(lines.contains { $0.hasSuffix(": denied") }, "\(lines)")
    }

    /// The relay's signed refusal is its last word, and a denial that never arrives is not
    /// reported as a denial.
    func testAnAnswerThatTheRelayRefusesIsNotRepeated() async throws {
        let a = try relay("a")
        add("one", to: a)
        FakeRelays.locked { a.script = { $0.path.hasSuffix("/answer") ? .json(400, Data(#"{"error":"bad signature"}"#.utf8)) : nil } }
        let d = desk()
        _ = await d.pollOnce()
        XCTAssertEqual(answers(a).count, 1)
        FakeRelays.locked { a.script = { $0.path.hasSuffix("/answer") ? .lost(0) : nil } }
        add("two", to: a, seconds: 2)
        owner.onAsk = { _ in .denied }
        let lines = await d.pollOnce()
        XCTAssertTrue(lines.contains { $0.contains("the relay did not take the denial") }, "\(lines)")
    }

    // MARK: Answers

    /// No answer in time posts nothing. An explicit Deny always posts a denial.
    func testATimeoutPostsNothingAndADenyAlwaysPosts() async throws {
        for others in [nil, ["iPhone"]] as [[String]?] {
            let a = try relay("r\(others?.count ?? 0)")
            add("quiet", to: a, others: others)
            owner.onAsk = { _ in .timedOut }
            let d = desk()
            _ = await d.pollOnce()
            _ = await d.pollOnce()
            XCTAssertEqual(answers(a).count, 0)
            XCTAssertEqual(state("quiet", a), "pending")
            add("no", to: a, others: others)
            owner.onAsk = { _ in .denied }
            _ = await d.pollOnce()
            XCTAssertEqual(state("no", a), "denied")
            try store.saveRelays([])
        }
    }

    /// The time on the card does not depend on the Mac's clock, and it has an upper limit.
    func testTheCardTimeIgnoresClockSkewAndHasALimit() async throws {
        let a = try relay("a")
        add("skewed", to: a, seconds: 60, age: 100)
        _ = await desk().pollOnce()
        XCTAssertEqual(state("skewed", a), "approved")
        XCTAssertGreaterThan(owner.timeouts.last ?? 0, 50)
        add("ahead", to: a, seconds: 60, age: -100)
        add("endless", to: a, seconds: 1_000_000)
        _ = await desk().pollOnce()
        XCTAssertEqual(owner.timeouts.count, 3)
        XCTAssertTrue(owner.timeouts.contains { $0 > 60 && $0 <= DeskSigner.maxCardTime }, "\(owner.timeouts)")
        XCTAssertTrue(owner.timeouts.allSatisfy { $0 <= DeskSigner.maxCardTime })
    }

    /// A signature that fails brings the card back with the reason. It signs again only after
    /// Try again.
    func testAFailedSignatureShowsTheCardAgain() async throws {
        let a = try relay("a")
        add("one", to: a)
        let d = desk()
        nonisolated(unsafe) var prompts = 0
        d.enclaveSign = { _, _, _, _ in prompts += 1; throw KeyError("The key gave no answer") }
        owner.onFailure = { [owner] _ in owner.cardCount < 3 ? .approved : .denied }
        _ = await d.pollOnce()
        XCTAssertEqual(prompts, 2)
        let failed = RequestPhase.signFailed(.other("The key gave no answer"))
        XCTAssertEqual(owner.phases, [.notReady, failed, failed])
        XCTAssertEqual(state("one", a), "denied")
    }

    /// A cancel is a decision to look again, so the card comes back as it was.
    func testACanceledPromptShowsTheCardAgain() async throws {
        let a = try relay("a")
        add("one", to: a)
        let d = desk()
        d.enclaveSign = { _, _, _, _ in throw KeyError("canceled", canceled: true) }
        owner.onAsk = { [owner] _ in owner.cardCount == 1 ? .approved : .denied }
        _ = await d.pollOnce()
        XCTAssertEqual(owner.phases, [.notReady, .notReady])
        XCTAssertNil(owner.asked[1].notSigned)
        XCTAssertEqual(owner.shown.first, .waitingForOwner(.biometry))
    }

    final class Context: LAContext, @unchecked Sendable {
        let gone = DispatchSemaphore(value: 0)
        override func invalidate() { gone.signal() }
    }

    /// The request ends on another device, or its time is over, while the Touch ID prompt is up:
    /// the prompt goes away.
    func testTouchIDPromptEndsWithTheRequest() async throws {
        let a = try relay("a")
        let d = desk()
        let ctx = Context()
        d.makeContext = { ctx }
        nonisolated(unsafe) var taken = 0
        d.enclaveSign = { _, _, _, c in
            FakeRelays.locked {
                a.requests[rid("one")]?.state = "failed"
                a.requests[rid("one")]?.result = "approved on iPhone"
            }
            if (c as! Context).gone.wait(timeout: .now() + 10) == .success { taken += 1 }
            throw KeyError("cancelled")
        }
        add("one", to: a)
        var lines = await d.pollOnce()
        try await wait("the prompt goes") { taken == 1 }
        XCTAssertTrue(lines.contains { $0.hasSuffix(": approved on iPhone") }, "\(lines)")
        add("two", to: a, seconds: 3)
        lines = await d.pollOnce()
        try await wait("the second prompt goes") { taken == 2 }
        XCTAssertEqual(answers(a).count, 0)
    }

    /// The outcome never comes from the text of the line, which holds the commit subject.
    func testTheOutcomeIsNotReadFromTheTitle() async throws {
        let a = try relay("a")
        add("one", to: a, subject: "Fix: approved list")
        owner.onAsk = { _ in .denied }
        let d = desk()
        d.startPolls()
        nonisolated(unsafe) var events: [DeskEvent] = []
        try await wait("the event") {
            events += d.takeResults().events.filter { $0.outcome != nil }
            return !events.isEmpty
        }
        XCTAssertEqual(events, [DeskEvent("a git signature \"Fix: approved list\": denied", .denied)])
    }
}

/// The YubiKey PIN on the cards, against a real ssh-agent with a software key.
final class DeskPINTests: XCTestCase {
    let q = DeskQueueTests()
    var agentPID: Int32 = 0
    var sock = ""
    var loads: [String] = []

    override func setUpWithError() throws {
        try q.setUpWithError()
        sock = q.dir.path + "/agent.sock"
        let blob = SSHSignature.p256PublicKeyBlob(x963: q.key.publicKey.x963Representation)
        try q.store.saveKeys([.init(name: "yk-git", line: try SSHPublicKey(blob: blob).line(comment: "yk"))])
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "eval $(ssh-agent -a \(sock) -s) >/dev/null; echo $SSH_AGENT_PID"]
        let out = Pipe()
        p.standardOutput = out
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        agentPID = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    override func tearDown() {
        if agentPID > 0 { kill(agentPID, SIGTERM) }
        q.tearDown()
    }

    func desk() -> DeskSigner {
        let from = q.desk()
        let d = DeskSigner(store: q.store, agent: AgentClient(socketPath: sock), approver: q.owner,
                           transport: from.transport, session: from.session)
        d.presenceProbe = { true }
        d.unlockedProbe = { true }
        d.yubiKeyPlugged = { true }
        d.pinTries = YubiKeyPINTries()
        d.watchInterval = 50_000_000
        d.keyCheckEvery = 0.05
        d.askEvery = 0.02
        d.askAtMost = 0.1
        d.loadYubiKey = { [self] pin, _ in
            loads.append(pin)
            return "Could not add card: agent refused operation"
        }
        return d
    }

    /// Two requests in a row must not send a third wrong PIN: the YubiKey would lock.
    func testWrongPINsAreCountedOverRequests() async throws {
        let a = try q.relay("a")
        let d = desk()
        q.owner.onPIN = { [q] _ in q.owner.pinSteps.count == 1 ? .pin("111111") : .timedOut }
        q.owner.onStuck = { _ in .denied }
        q.add("one", to: a, key: "yk-git")
        _ = await d.pollOnce()
        XCTAssertEqual(loads, ["111111"])
        // The next card tells about the failed try.
        q.owner.onPIN = { _ in .pin("222222") }
        q.add("two", to: a, key: "yk-git")
        _ = await d.pollOnce()
        XCTAssertEqual(loads, ["111111", "222222"])
        XCTAssertEqual(q.owner.pinSteps, [.first, .wrong, .wrong, .blocked])
        XCTAssertEqual(q.state("two", a), "denied")
        // No PIN any more: a card with Deny, or left to the other device.
        let cards = q.owner.cardCount
        q.add("three", to: a, key: "yk-git")
        q.add("four", to: a, key: "yk-git", others: ["iPhone"])
        let lines = await d.pollOnce()
        XCTAssertEqual(q.owner.cardCount, cards)
        XCTAssertEqual(loads.count, 2)
        XCTAssertEqual(q.owner.pinSteps.last, .blocked)
        XCTAssertEqual(q.state("three", a), "denied")
        XCTAssertEqual(q.state("four", a), "pending")
        XCTAssertTrue(lines.contains { $0.contains("YubiKey not loaded, left to iPhone") }, "\(lines)")
        XCTAssertEqual(d.availableKeys(unlocked: true), [], "a key that cannot sign is listed")
    }

    /// A failure that never used the PIN costs no try.
    /// And the card never says that the PIN was wrong.
    func testAFailureBeforeThePINIsNotCounted() async throws {
        let a = try q.relay("a")
        let d = desk()
        d.loadYubiKey = { [self] pin, _ in loads.append(pin); return YubiKeyLoader.notTried + "a YubiKey PIN has 6 to 8 characters" }
        q.owner.onPIN = { [q] _ in q.owner.pinSteps.count <= 3 ? .pin("111") : .denied }
        q.add("one", to: a, key: "yk-git")
        _ = await d.pollOnce()
        XCTAssertEqual(loads.count, 3)
        XCTAssertEqual(d.pinTries.failed, 0)
        XCTAssertEqual(q.owner.pinSteps, [.first, .notAPIN, .notAPIN, .notAPIN])
    }

    /// Deny on the PIN card is a Deny for every device. No answer posts nothing.
    func testDenyOnThePINCard() async throws {
        let a = try q.relay("a")
        let d = desk()
        q.owner.onPIN = { _ in .denied }
        q.add("one", to: a, key: "yk-git", others: ["iPhone"])
        _ = await d.pollOnce()
        XCTAssertEqual(q.state("one", a), "denied")
        q.owner.onPIN = { _ in .timedOut }
        q.add("two", to: a, key: "yk-git")
        _ = await d.pollOnce()
        XCTAssertEqual(q.state("two", a), "pending")
        XCTAssertEqual(loads, [])
    }

    /// The request ended while the owner typed: the PIN is not used.
    func testNoPINTryForARequestThatEnded() async throws {
        let a = try q.relay("a")
        q.add("one", to: a, key: "yk-git", others: ["iPhone"])
        q.owner.onPIN = { [q] _ in
            FakeRelays.locked { a.requests[rid("one")]?.state = "failed" }
            q.owner.waitForDismiss(10)
            return .pin("111111")
        }
        _ = await desk().pollOnce()
        XCTAssertGreaterThan(q.owner.dismissals, 0)
        XCTAssertEqual(loads, [])
    }
}
#endif
