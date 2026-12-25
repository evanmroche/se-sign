import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// The calls of the iPhone app, against relays on loopback.
@MainActor
final class PhoneEngineTests: XCTestCase {
    /// The keychain and the defaults in memory.
    private let push = PushTests()
    private let core = CoreTests()
    private var dir: URL!
    private var clock = Clock()
    private var lines = ["login": "ecdsa-sha2-nistp256 AAAA one"]

    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var _now = Date()
        var now: Date { lock.withLock { _now } }
        func pass(_ s: TimeInterval) { lock.withLock { _now += s } }
    }

    /// Holds the calls of a relay back until the test lets them go.
    private final class Gate: @unchecked Sendable {
        private let s = DispatchSemaphore(value: 0)
        func wait() { _ = s.wait(timeout: .now() + 20) }
        func open(_ n: Int = 1) { for _ in 0..<n { s.signal() } }
    }

    override func setUp() async throws {
        clock = Clock()
        try push.setUpWithError()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("engine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Store.testFolder = dir
    }

    override func tearDown() async throws {
        // In an async function, the plain name means the async one.
        let end: () -> Void = push.tearDown
        end()
        Store.testFolder = nil
        try? FileManager.default.removeItem(at: dir)
    }

    private func engine(limit: TimeInterval = 5, app: AppBuild? = nil) -> PhoneEngine {
        let signer = push.signer, clock = clock, core = core
        var s = PhoneEngine.Services(client: { RelayClient(relay: $0, signer: signer) }, keyLines: { [unowned self] in lines },
                                     checkContext: { core.context() }, app: { app }, topic: push.topic, deviceName: "Ann's iPhone", now: { clock.now })
        s.listLimit = limit
        s.removeLimit = limit
        return PhoneEngine(s)
    }

    /// A paired relay that says it can send banners.
    @discardableResult
    private func relay(_ name: String, paired: Bool = true, state: String = "ok") throws -> FakeRelay {
        let f = try FakeRelay(device: push.signer.key.publicKey)
        push.fakes.append(f)
        if paired {
            var r = f.relay
            r.name = name
            r.device = "phone"
            Store.save(r)
        }
        answer(f, state: state)
        return f
    }

    /// `list`: the open requests, asked at each call. A handler can hold the call back.
    private func answer(_ f: FakeRelay, state: String = "ok", list: @escaping () -> [SignRequest] = { [] },
                        other: @escaping (FakeRelay.Call) -> FakeRelay.Reply? = { _ in nil }) {
        let direct = push.direct(state)
        f.handler = { c in
            if let r = other(c) { return r }
            switch c.path {
            case "/v1/status": return .json(200, #"{"version":"1.4.0","push":\#(direct)}"#)
            case "/v1/requests": return .json(200, #"{"requests":\#(String(decoding: try! JSONEncoder().encode(list()), as: UTF8.self))}"#)
            default: return nil
            }
        }
    }

    private func request(_ rid: String, at created: Int = 0) -> SignRequest {
        let now = Int(Date().timeIntervalSince1970)
        var r = core.request(key: "login", data: Data([1]), publicKey: core.loginBlob, expires: now + 60)
        (r.id, r.created) = (rid.padding(toLength: 22, withPad: "A", startingAt: 0), now + created)
        return r
    }

    private func calls(_ f: FakeRelay, _ path: String) -> Int { f.calls.filter { $0.path == path }.count }
    private func tokens(_ f: FakeRelay) -> [String] {
        f.calls.filter { $0.path == "/v1/token" }.map { ((try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any])?["apns_token"] as? String ?? "none" }
    }

    /// Waits until something is so, and fails after 10 s.
    private func until(_ what: String, _ ok: () -> Bool) async {
        let end = Date().addingTimeInterval(10)
        while !ok() {
            guard Date() < end else { return XCTFail("never: \(what)") }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    // MARK: The list of requests

    func testSlowRelaysDoNotDelayTheOthers() async throws {
        for name in ["a", "b"] { try relay(name).handler = { _ in .silent } }
        let good = try relay("c"), r = request("one")
        answer(good, list: { [r] })
        let e = engine(limit: 1.5), start = Date()
        let all = Task { await e.refresh() }
        await until("the request of c") { e.waiting.open.count == 1 }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.2)
        XCTAssertEqual(e.checked.count, 1)
        await all.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 2.8, "the two did not run at the same time")
        XCTAssertEqual(e.checked.count, 3)
        XCTAssertEqual(e.pollFaults.count, 2)
        for f in e.pollFaults.values { XCTAssertTrue(f.unreachable) }
        XCTAssertNotNil(Store.relayRecords[good.relay.rk]?.lastAnswer)
    }

    /// The answer of the first call is from before the owner's answer, so it must not come back.
    func testRefreshDuringARefresh() async throws {
        let f = try relay("a"), gate = Gate(), old = request("old"), new = request("new")
        var n = 0
        answer(f, other: { c in
            guard c.path == "/v1/requests" else { return nil }
            n += 1
            let list = n == 1 ? [old] : [new]
            if n == 1 { gate.wait() }
            return .json(200, #"{"requests":\#(String(decoding: try! JSONEncoder().encode(list), as: UTF8.self))}"#)
        })
        let e = engine()
        var seen: [String] = []
        let watch = e.$waiting.sink { seen += $0.items.map(\.request.id) }
        defer { watch.cancel() }
        let first = Task { await e.refresh(again: false) }
        await until("the first call") { n == 1 }
        // The timer waits for the call that runs. Two more by the owner make one call.
        let others = [false, true, true].map { again in Task { await e.refresh(again: again) } }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(n, 1)
        gate.open()
        await first.value
        for t in others { await t.value }
        XCTAssertEqual(n, 2)
        XCTAssertEqual(Set(seen), [new.id])
        await e.refresh(again: false)
        XCTAssertEqual(n, 3)
    }

    func testAnAnswerAfterTheRemovalIsDropped() async throws {
        let f = try relay("a"), gate = Gate(), r = request("one"), stay = try relay("b")
        answer(f, other: { c in
            if c.method == "DELETE" { return .json(200, #"{"ok":true}"#) }
            gate.wait()
            return c.path == "/v1/requests" ? .json(200, #"{"requests":\#(String(decoding: try! JSONEncoder().encode([r]), as: UTF8.self))}"#) : .json(401, #"{"error":"unauthorized"}"#)
        })
        let e = engine(), all = Task { await e.refresh() }
        await until("both calls") { self.calls(f, "/v1/requests") == 1 && self.calls(f, "/v1/status") == 1 }
        let done = await e.remove(e.relays.first { $0.rk == f.relay.rk }!)
        XCTAssertEqual(done, .removed)
        gate.open(5)
        await all.value
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(e.relays.map(\.rk), [stay.relay.rk])
        XCTAssertEqual(e.waiting.items, [])
        XCTAssertEqual(e.checked, [stay.relay.rk])
        XCTAssertTrue(e.pollFaults.isEmpty && e.pushFaults.isEmpty && e.keyFaults.isEmpty)
        XCTAssertNil(e.statuses[f.relay.rk])
        XCTAssertNil(Store.relayRecords[f.relay.rk])
        let home = e.snapshot(keys: PhoneKeys(signing: [.init(key: .login)], transport: .init(key: .transport)), notices: .init(.allowed), app: AppLife(version: "1"))
        XCTAssertEqual(home.relays.count, 1)
        XCTAssertNil(home.relays[0].trouble)
    }

    func testARequestThatIsGoneShowsItsEnd() async throws {
        let f = try relay("a"), rk = f.relay.rk
        let elsewhere = request("one", at: -3), own = request("two", at: -2), lost = request("three", at: -1)
        var list = [own, elsewhere, lost]
        answer(f, list: { list }, other: { c in
            guard c.path == "/v1/requests/\(elsewhere.id)" else { return nil }
            var r = elsewhere
            (r.state, r.result) = ("failed", "denied on mac-desk")
            return .json(200, String(decoding: try! JSONEncoder().encode(r), as: UTF8.self))
        })
        let e = engine()
        await e.refresh()
        XCTAssertEqual(e.waiting.open.map(\.request.id), [elsewhere, own, lost].map(\.id), "the oldest first")
        // The card in the notification answered this one.
        let v = Checks.content(own, relay: Store.relay(rk: rk)!, context: core.context())
        Store.add(HistoryEntry(date: clock.now, v, request: own, relay: Store.relay(rk: rk)!, result: .approved, asked: clock.now, words: .iPhone))
        list = []
        await e.refresh()
        await until("two ends") { e.waiting.items.count == 2 }
        XCTAssertEqual(e.waiting.open, [])
        XCTAssertEqual(e.waiting.items.map(\.end?.result), [.deniedOn("mac-desk"), .approved])
        XCTAssertEqual(calls(f, "/v1/requests/\(own.id)"), 0, "this device knows its own answer")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(e.waiting.items.count, 2, "nobody said how the third one ended")
        clock.pass(4)
        e.sweep()
        XCTAssertEqual(e.waiting.items.count, 2)
        clock.pass(1)
        e.sweep()
        XCTAssertEqual(e.waiting.items, [])
    }

    /// A relay that stops to answer keeps its rows until their time is over.
    func testRowsOfASilentRelay() async throws {
        let f = try relay("a"), r = request("one")
        answer(f, list: { [r] })
        let e = engine(limit: 0.5)
        await e.refresh()
        f.handler = { _ in .silent }
        await e.refresh()
        XCTAssertEqual(e.pollFaults.count, 1)
        e.sweep()
        XCTAssertEqual(e.waiting.open.count, 1)
        clock.pass(61)
        e.sweep()
        XCTAssertEqual(e.waiting.items, [])
    }

    // MARK: The push address

    private func link(_ f: FakeRelay, name: String = "vm") throws -> PairingLink {
        // The link must have https, so the fake gets its real address later.
        try PairingLink("agentsign://pair?v=1&name=\(name)&url=https://127.0.0.1:\(f.port)&key=\(f.relay.key)&code=\(Data(repeating: 2, count: 16).base64URL)")
    }

    private func pairingEngine() -> PhoneEngine {
        let signer = push.signer, clock = clock, core = core
        return PhoneEngine(.init(client: { r in
            var plain = r
            plain.url = URL(string: r.url.absoluteString.replacingOccurrences(of: "https:", with: "http:"))!
            return RelayClient(relay: plain, signer: signer)
        }, keyLines: { [unowned self] in lines }, checkContext: { core.context() }, app: { nil }, topic: push.topic, deviceName: "Ann's iPhone", now: { clock.now }))
    }

    private var transport: Data { push.signer.key.publicKey.x963Representation }

    /// iOS gives the address while the pairing runs. The relay has none then, and nothing may say that
    /// it has. It gets the address after the owner's yes, and the engine of the next start knows that.
    func testAnAddressThatComesDuringThePairing() async throws {
        let f = try relay("vm", paired: false), e = pairingEngine(), gate = Gate(), rk = f.relay.rk
        answer(f, other: { c in
            if c.path == "/v1/pair" { gate.wait() }
            return nil
        })
        let l = try link(f), pairing = Task { try await e.pair(l, transport: transport) }
        await until("the pairing") { self.calls(f, "/v1/pair") == 1 }
        Store.apnsToken = "aa"
        await e.syncPush()
        gate.open(3)
        let done = try await pairing.value
        XCTAssertEqual(done.offer, .olderRelay, "this pairing answer has no push state")
        XCTAssertEqual(done.relay.device, "Ann's iPhone")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(f.calls.first { $0.path == "/v1/pair" }).body) as? [String: Any])
        XCTAssertEqual(body["apns_token"] as? String, "")
        XCTAssertNil(Store.pushSent(rk).flatMap { $0.token.isEmpty ? nil : $0.token })
        await e.syncPush()
        XCTAssertEqual(Set(tokens(f)), [""], "no yes, no address")
        XCTAssertEqual(e.banners(rk), .notAsked)

        await e.setBanners(true, rk: rk)
        XCTAssertEqual(tokens(f).last, "aa")
        XCTAssertEqual(e.banners(rk), .on)
        let sent = tokens(f).count
        clock.pass(3600)
        await pairingEngine().syncPush()
        XCTAssertEqual(tokens(f).count, sent, "sent once")

        await e.setBanners(false, rk: rk)
        XCTAssertEqual(tokens(f).last, "")
        XCTAssertEqual(e.banners(rk), .off)
        // A new pairing asks again.
        gate.open()
        _ = try await e.pair(l, transport: transport)
        XCTAssertEqual(e.banners(rk), .notAsked)
    }

    /// A failed address is sent again, and a good poll does not hide the error.
    func testAFailedAddressIsSentAgain() async throws {
        let f = try relay("a"), rk = f.relay.rk
        Store.apnsToken = "aa"
        Store.setBanners(true, rk)
        var fails = true
        // Each error has its own text, so the test sees when the second answer is there.
        var tries = 0
        answer(f, other: { c in
            guard fails, c.path == "/v1/token" else { return nil }
            tries += 1
            return .json(500, #"{"error":"cannot save pairing.json, try \#(tries)"}"#)
        })
        let e = engine()
        await e.refresh()
        await until("the first try") { e.pushFaults[rk] != nil }
        await e.refresh()
        await e.refresh()
        XCTAssertNil(e.pollFaults[rk])
        XCTAssertNotNil(e.pushFaults[rk])
        XCTAssertEqual(e.banners(rk), .noAddress)
        XCTAssertEqual(tokens(f).count, 1, "not with each poll")
        let since = try XCTUnwrap(Store.relayRecords[rk]?.addressMissing)
        clock.pass(60)
        await e.refresh()
        await until("the second try") { self.tokens(f).count == 2 }
        await until("its error") { e.pushFaults[rk]?.text.contains("try 2") == true }
        XCTAssertEqual(Store.relayRecords[rk]?.addressMissing, since, "it lasts since the first time")
        fails = false
        await e.cameToFront()
        // The address counts as sent before the call ends, and the fault goes at its end.
        await until("the address") { e.pushFaults[rk] == nil }
        XCTAssertEqual(e.banners(rk), .on)
        XCTAssertNil(Store.relayRecords[rk]?.addressMissing)
    }

    func testAnotherAddressAndADroppedOne() async throws {
        let f = try relay("a"), rk = f.relay.rk, e = engine()
        Store.setBanners(true, rk)
        await e.syncPush()
        XCTAssertEqual(tokens(f), [], "iOS gave none yet")
        XCTAssertEqual(e.banners(rk), .noAddress)
        Store.apnsToken = "aa"
        await e.syncPush()
        Store.apnsToken = "bb"
        XCTAssertEqual(e.banners(rk), .noAddress)
        await e.syncPush()
        await e.syncPush()
        XCTAssertEqual(tokens(f), ["aa", "bb"])
        // The relay lost it. Alone, the app waits 10 minutes. `Send now` does not wait.
        answer(f, state: "no_address")
        clock.pass(60)
        await e.syncPush()
        XCTAssertEqual(tokens(f).count, 2)
        XCTAssertEqual(e.banners(rk), .noAddress)
        await e.sendAddress(rk: rk)
        XCTAssertEqual(tokens(f).count, 3)
        XCTAssertEqual(e.banners(rk), .on)
        clock.pass(1)
        await e.syncPush()
        XCTAssertEqual(tokens(f).count, 3, "the tap counts once")
    }

    private func hasAsked(_ e: PhoneEngine, _ rk: String) -> Bool? {
        e.snapshot(keys: PhoneKeys(), notices: nil, app: AppLife(version: "1.0.0")).relays.first { $0.id == rk }?.hasAsked
    }

    /// The first request says that an agent is connected. A new start of the app still knows it.
    func testTheFirstRequestConnectsTheAgent() async throws {
        let f = try relay("a"), rk = f.relay.rk, r = request("one"), e = engine()
        var list: [SignRequest] = []
        answer(f, list: { list })
        await e.refresh()
        XCTAssertEqual(hasAsked(e, rk), false)
        list = [r]
        await e.refresh()
        XCTAssertEqual(hasAsked(e, rk), true)
        list = []
        await e.refresh()
        XCTAssertEqual(hasAsked(engine(), rk), true)
    }

    /// An install from before this rule has no note, but a history.
    func testAHistoryCountsAsAConnectedAgent() throws {
        let f = try relay("a"), r = request("one"), relay = f.relay
        XCTAssertEqual(hasAsked(engine(), relay.rk), false)
        let v = Checks.content(r, relay: relay, context: core.context())
        Store.add(HistoryEntry(date: clock.now, v, request: r, relay: relay, result: .denied, asked: clock.now, words: .iPhone))
        XCTAssertEqual(hasAsked(engine(), relay.rk), true)
    }

    /// `Not now`: the relay gets no push address, also not a later one, and the question is over.
    func testNotNowSendsNoAddress() async throws {
        let f = try relay("a"), rk = f.relay.rk, e = engine()
        Store.apnsToken = "aa"
        XCTAssertEqual(e.banners(rk), .notAsked)
        await e.setBanners(false, rk: rk)
        Store.apnsToken = "bb"
        clock.pass(3600)
        await e.syncPush()
        XCTAssertFalse(tokens(f).contains { !$0.isEmpty })
        XCTAssertEqual(e.banners(rk), .off)
        // A new start of the app reads the same answer.
        XCTAssertEqual(engine().banners(rk), .off)
    }

    /// A relay that had the address before there was a question keeps it.
    func testAnOlderPairingStaysOn() async throws {
        let f = try relay("a"), rk = f.relay.rk
        XCTAssertNil(Store.banners(rk))
        Store.testDefaults?.set(try JSONEncoder().encode([rk: "aa"]), forKey: "tokenSent")
        XCTAssertEqual(Store.banners(rk), true)
        Store.apnsToken = "aa"
        let e = engine()
        await e.syncPush()
        XCTAssertEqual(tokens(f), ["aa"])
        XCTAssertEqual(Store.banners(rk), true)
        XCTAssertEqual(e.banners(rk), .on)
    }

    // MARK: Pairing

    func testAPairingThatDoesNotWorkKeepsNothing() async throws {
        let f = try relay("vm", paired: false), e = pairingEngine()
        func trouble(_ l: PairingLink, _ t: Data?) async -> PairTrouble? {
            do { _ = try await e.pair(l, transport: t); return nil } catch { return (error as? PairError)?.trouble }
        }
        var t = await trouble(try link(f), nil)
        XCTAssertEqual(t, .noKeys)
        answer(f, other: { _ in .json(409, #"{"error":"device name iPhone is taken by another device. Unpair it first, or pair under another name."}"#) })
        t = await trouble(try link(f), transport)
        XCTAssertEqual(t, .deviceTaken)
        XCTAssertEqual(e.relays, [])
        let other = try relay("vm")
        e.reload()
        t = await trouble(try link(f), transport)
        XCTAssertEqual(t, .nameTaken(relay: "vm", rk: other.relay.rk))
        XCTAssertEqual(Store.entries, [])
    }

    // MARK: Removing

    func testRemoveWithNoAnswer() async throws {
        let f = try relay("a"), rk = f.relay.rk
        Store.apnsToken = "aa"
        Store.setBanners(true, rk)
        let e = engine(limit: 0.5)
        await e.syncPush()
        XCTAssertNotNil(push.items[rk])
        answer(f, other: { $0.method == "DELETE" ? .silent : nil })
        let start = Date(), done = await e.remove(e.relays[0])
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertEqual(done, .finishOnServer(command: "sudo agent-sign unpair 'phone'"))
        XCTAssertEqual(e.relays, [])
        XCTAssertTrue(push.items.isEmpty, "the notification key goes too")
        XCTAssertNil(Store.banners(rk))
        XCTAssertEqual(Store.entries.map(\.content), [.event(.removedRelay, "a")])
        XCTAssertTrue(e.removing.isEmpty)
        XCTAssertEqual(RelayPageModel.result(done, relay: "a")?.fact, "Finish on the server")
    }

    func testRemoveAll() async throws {
        let gone = try relay("a"), unsaved = try relay("b")
        try relay("c")
        // This one removed the iPhone before.
        answer(gone, other: { $0.method == "DELETE" ? .json(401, #"{"error":"unauthorized"}"#) : nil })
        answer(unsaved, other: { $0.method == "DELETE" ? .json(500, #"{"error":"the relay blocks this device now, but could not save that"}"#) : nil })
        let e = engine(), all = await e.removeAll()
        XCTAssertEqual(all.map(\.relay.name), ["a", "b", "c"])
        XCTAssertEqual(all.map(\.result), [.removed, .notSaved, .removed])
        XCTAssertEqual(e.relays, [])
    }

    // MARK: The key list

    func testAKeyListThatFailedIsSentAgain() async throws {
        let f = try relay("a"), rk = f.relay.rk, good = try relay("b"), e = engine()
        var fails = true
        answer(f, other: { c in fails && c.path == "/v1/keys" ? .json(409, #"{"error":"key name login is held by another device"}"#) : nil })
        lines["git"] = "ecdsa-sha2-nistp256 BBBB two"
        let failed = await e.sendKeys()
        XCTAssertEqual(failed, ["a"])
        XCTAssertEqual(calls(good, "/v1/keys"), 1)
        XCTAssertEqual(Store.relay(rk: rk)?.keysStale, true)
        XCTAssertNil(Store.relay(rk: good.relay.rk)?.keysStale)
        await e.refresh()
        XCTAssertEqual(calls(f, "/v1/keys"), 1, "once a minute")
        XCTAssertEqual(e.keyFaults[rk]?.trouble(relay: "a"), .keyHeld("login"))
        fails = false
        clock.pass(60)
        await e.refresh()
        await until("the list") { Store.relay(rk: rk)?.keysStale == nil }
        await until("no error") { e.keyFaults[rk] == nil }
        XCTAssertEqual(calls(good, "/v1/keys"), 1, "only the relay that lacks it")
        XCTAssertEqual(Store.relayRecords[rk]?.sentKeys, lines)
        XCTAssertNil(Store.relayRecords[rk]?.keysMissing)
        await e.sendKeys(to: good.relay.rk)
        XCTAssertEqual([calls(f, "/v1/keys"), calls(good, "/v1/keys")], [2, 2])
    }

    /// A key that is made while the list is under way must reach the relay too.
    func testAKeyChangeDuringTheCall() async throws {
        let f = try relay("a"), gate = Gate(), e = engine()
        answer(f, other: { c in
            if c.path == "/v1/keys" { gate.wait() }
            return nil
        })
        let first = Task { await e.sendKeys() }
        await until("the call") { self.calls(f, "/v1/keys") == 1 }
        lines["git"] = "ecdsa-sha2-nistp256 BBBB two"
        let second = Task { await e.sendKeys() }
        try await Task.sleep(nanoseconds: 50_000_000)
        gate.open(2)
        _ = await first.value
        _ = await second.value
        XCTAssertEqual(calls(f, "/v1/keys"), 2)
        XCTAssertEqual(Store.relayRecords[f.relay.rk]?.sentKeys, lines)
        XCTAssertNil(Store.relay(rk: f.relay.rk)?.keysStale)
    }

    func testNoKeyListWithNoKey() async throws {
        let f = try relay("a"), e = engine()
        lines = [:]
        let failed = await e.sendKeys()
        XCTAssertEqual(failed, ["a"])
        XCTAssertEqual(calls(f, "/v1/keys"), 0)
    }
}
