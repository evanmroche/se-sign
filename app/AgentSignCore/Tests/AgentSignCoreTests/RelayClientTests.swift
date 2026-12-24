import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// RelayClient against a fake relay on loopback: request signature versions, what counts as a
/// success, deadlines, size limits, redirects, canceled calls, and connection reuse.
final class RelayClientTests: XCTestCase {
    let signer = FallbackTests.SoftSigner()
    var fakes: [FakeRelay] = []
    var saved = RelayClient.recordAuth
    var recorded: [RelayClient.AuthVersion] = []

    override func setUp() {
        RelayClient.resetRoutes()
        saved = RelayClient.recordAuth
        RelayClient.recordAuth = { [unowned self] _, v in recorded.append(v) }
    }

    override func tearDown() {
        RelayClient.recordAuth = saved
        fakes.forEach { $0.stop() }
        fakes = []
    }

    func fake(_ mode: FakeRelay.Mode, paired: Bool = true) throws -> FakeRelay {
        let f = try FakeRelay(mode, device: paired ? signer.key.publicKey : nil)
        fakes.append(f)
        return f
    }

    func client(_ r: Relay, useLocal: Bool = false) -> RelayClient { RelayClient(relay: r, signer: signer, useLocal: useLocal) }

    func failure(_ body: () async throws -> Void) async -> Error? {
        do { try await body() } catch { return error }
        return nil
    }

    // MARK: Request signature versions

    func testAuthMessageV2NamesTheRelay() {
        let m = RelayClient.phoneAuthMessage(rk: "0011223344556677", method: "GET", path: "/v1/requests", time: 1700000000, nonce: "n", body: Data())
        XCTAssertEqual(String(data: m, encoding: .utf8),
                       "agent-sign-phone-v2\n0011223344556677\nGET\n/v1/requests\n1700000000\nn\ne3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    func testNewRelayGetsOnlyV2() async throws {
        let f = try fake(.new)
        _ = try await client(f.relay).pending()
        try await client(f.relay).presence(active: true, keys: ["git"])
        XCTAssertEqual(f.versions, [2, 2])
        XCTAssertEqual(recorded.first, .v2)
    }

    func testOldRelayGetsV1AndIsRemembered() async throws {
        let f = try fake(.old)
        let r = f.relay
        _ = try await client(r).pending()
        XCTAssertEqual(f.versions, [2, 1])
        // Another client for the same relay goes to v1 at once.
        _ = try await client(r).pending()
        XCTAssertEqual(f.versions, [2, 1, 1])
        XCTAssertEqual(recorded, [])
        // After 10 minutes v2 gets a new try. More v1 calls do not move that time.
        let later = Date().addingTimeInterval(AuthMemory.v1For + 1)
        XCTAssertEqual(AuthMemory.shared.versions(r), [.v1, .v2])
        AuthMemory.shared.worked(.v1, r, now: Date().addingTimeInterval(AuthMemory.v1For - 1))
        XCTAssertEqual(AuthMemory.shared.versions(r, now: later), [.v2, .v1])
    }

    /// Another process of this device used v2 first, so the relay refuses v1 while this process
    /// still remembers v1.
    func testUpdatedRelayThatRefusesV1GetsV2() async throws {
        let f = try fake(.old)
        let r = f.relay
        _ = try await client(r).pending()
        f.mode = .new
        AuthMemory.shared.reset()
        _ = try await client(r).pending() // marks the device on the relay
        AuthMemory.shared.worked(.v1, r)
        f.clear()
        _ = try await client(r).pending()
        XCTAssertEqual(f.versions, [1, 2])
        _ = try await client(r).pending()
        XCTAssertEqual(f.versions, [1, 2, 2])
    }

    func testUnpairedDeviceIsNotRememberedAsV1() async throws {
        let f = try fake(.new, paired: false)
        let e = await failure { _ = try await client(f.relay).pending() } as? RelayError
        XCTAssertEqual(e?.status, 401)
        XCTAssertEqual(e?.description, "unauthorized")
        XCTAssertEqual(f.calls.count, 2)
        XCTAssertEqual(AuthMemory.shared.versions(f.relay), [.v2, .v1])
    }

    func testMarkedRelayNeverGetsV1() async throws {
        let f = try fake(.old)
        var r = f.relay
        let unmarked = r
        r.authV2 = true
        let e = await failure { _ = try await client(r).pending() } as? RelayError
        XCTAssertEqual(e?.status, 401)
        // Nor through a copy of the relay from before the mark.
        _ = await failure { _ = try await client(unmarked).pending() }
        XCTAssertEqual(f.versions, [2, 2])
        // A new pairing starts again.
        var again = r
        again.paired = r.paired.addingTimeInterval(5)
        again.authV2 = nil
        _ = try await client(again).pending()
        XCTAssertEqual(f.versions, [2, 2, 2, 1])
    }

    /// Only a 401 that the relay signed may start v1.
    func testNoV1AfterAnUnsignedOrOtherError() async throws {
        let f = try fake(.new)
        f.handler = { _ in .raw(401, #"{"error":"unauthorized"}"#, signature: nil, headers: [:]) }
        let e = await failure { _ = try await client(f.relay).pending() } as? RelayError
        XCTAssertEqual(e?.unsigned, true)
        f.handler = { _ in .json(403, #"{"error":"source address not allowed"}"#) }
        _ = await failure { _ = try await client(f.relay).pending() }
        XCTAssertEqual(f.versions, [2, 2])
    }

    func testMarkComesAfterAnHourOfV2() throws {
        var r = Relay(name: "vm", url: URL(string: "https://a.b")!, key: "AA")
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(r.noteAuth(.v1, now: t))
        XCTAssertTrue(r.noteAuth(.v2, now: t))
        XCTAssertFalse(r.noteAuth(.v2, now: t.addingTimeInterval(3600)))
        XCTAssertNil(r.authV2)
        // A rollback to v1 starts the hour again.
        XCTAssertTrue(r.noteAuth(.v1, now: t.addingTimeInterval(3601)))
        XCTAssertNil(r.authV2Since)
        XCTAssertTrue(r.noteAuth(.v2, now: t.addingTimeInterval(7200)))
        XCTAssertNil(r.authV2)
        XCTAssertTrue(r.noteAuth(.v2, now: t.addingTimeInterval(10801)))
        XCTAssertEqual(r.authV2, true)
        XCTAssertFalse(r.noteAuth(.v1, now: t.addingTimeInterval(10802)))
        XCTAssertEqual(try JSONDecoder().decode(Relay.self, from: JSONEncoder().encode(r)), r)
        // A start in the future (the clock was wrong) starts again, or the mark would never come.
        r.authV2 = nil
        r.authV2Since = t.addingTimeInterval(1e9)
        XCTAssertTrue(r.noteAuth(.v2, now: t))
        XCTAssertEqual(r.authV2Since, t)
        // A record from before has neither field.
        let old = Data(#"[{"name":"mac","url":"https://mac.example.ts.net:8443","key":"AA","paired":0}]"#.utf8)
        let loaded = try JSONDecoder().decode([Relay].self, from: old)
        XCTAssertNil(loaded[0].authV2)
        XCTAssertNil(loaded[0].authV2Since)
    }

    func testDeskStoreKeepsTheMark() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ssrc-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DeskStore(dir: dir)
        var a = Relay(name: "a", url: URL(string: "https://a.b")!, key: Data(repeating: 1, count: 32).base64URL)
        let b = Relay(name: "b", url: URL(string: "https://b.b")!, key: Data(repeating: 2, count: 32).base64URL)
        a.authV2Since = Date().addingTimeInterval(-3700)
        try store.saveRelays([a, b])
        store.noteAuth(rk: a.rk, version: .v2)
        store.noteAuth(rk: "gone", version: .v2)
        XCTAssertEqual(store.relays.map(\.name), ["a", "b"])
        XCTAssertEqual(store.relays.map(\.authV2), [true, nil])
    }

    // MARK: What counts as a success

    /// A signed error body that comes back with status 200 is still an error.
    func testSignedErrorWithStatus200IsAnError() async throws {
        let f = try fake(.new)
        f.handler = { _ in .json(200, #"{"error":"unauthorized"}"#) }
        let c = client(f.relay)
        for call in [{ try await c.updateKeys(["git": "x"]) }, { try await c.sendToken("t", env: "production") },
                     { try await c.presence(active: true, keys: []) }, { try await c.removeDevice() }] as [() async throws -> Void] {
            let e = await failure(call) as? RelayError
            XCTAssertEqual(e?.description, "unauthorized")
        }
        // The status decides about v1, so a body like this does not start it.
        XCTAssertEqual(f.versions, [2, 2, 2, 2])
        XCTAssertEqual(recorded, [])
    }

    func testSuccessNeedsItsShape() async throws {
        let f = try fake(.new)
        let c = client(f.relay)
        try await c.updateKeys(["login": "x", "git": "y"])
        try await c.sendToken("t", env: "production")
        for body in [#"{"requests":[]}"#, #"{"ok":false}"#, "[]", "null", ""] {
            f.handler = { _ in .json(200, body) }
            let token = await failure { try await c.sendToken("t", env: "production") }
            XCTAssertNotNil(token, body)
            let keys = await failure { try await c.updateKeys(["git": "y"]) }
            XCTAssertNotNil(keys, body)
        }
        // An older answer, for another key set.
        f.handler = { _ in .json(200, #"{"keys":["git","login"],"ok":true}"#) }
        let e = await failure { try await c.updateKeys(["git": "y"]) }
        XCTAssertNotNil(e)
    }

    func testRemoveDevice() async throws {
        let f = try fake(.new)
        try await client(f.relay).removeDevice()
        XCTAssertEqual(f.calls.map(\.method), ["DELETE"])
        XCTAssertEqual(f.calls.map(\.path), ["/v1/device"])
        XCTAssertEqual(f.calls.map(\.body), [Data()])
        let after = await failure { _ = try await client(f.relay).pending() } as? RelayError
        XCTAssertEqual(after?.status, 401)
        let old = try fake(.old)
        let e = await failure { try await client(old.relay).removeDevice() } as? RelayError
        XCTAssertEqual(e?.status, 404)
    }

    /// An answer recorded earlier does not prove the key: each proof asks for a new path.
    func testRecordedAnswerDoesNotProveTheKey() async throws {
        let f = try fake(.new, paired: false)
        let proven = await client(f.relay).provesKey()
        XCTAssertTrue(proven)
        let body = #"{"error":"unauthorized"}"#
        let paths = f.calls.map(\.path) + ["/v1/requests"]
        for p in paths {
            let sig = f.signature(p, body)
            f.handler = { _ in .raw(401, body, signature: sig, headers: [:]) }
            let replayed = await client(f.relay).provesKey()
            XCTAssertFalse(replayed, p)
        }
        // The relay signs answers only for well-formed IDs.
        let id = try XCTUnwrap(f.calls.first?.path.components(separatedBy: "/").last)
        XCTAssertEqual(Data(base64URL: id)?.count, 16)
    }

    /// A recorded request list is no proof that the relay is at the URL.
    func testProblemNeedsAFreshAnswer() async throws {
        let f = try fake(.new)
        let good = await client(f.relay).problem()
        XCTAssertNil(good)
        let sig = f.signature("/v1/requests", #"{"requests":[]}"#)
        f.handler = { _ in .raw(200, #"{"requests":[]}"#, signature: sig, headers: [:]) }
        _ = try await client(f.relay).pending()
        let replayed = await client(f.relay).problem()
        XCTAssertNotNil(replayed)
        // A relay that does not take this device's calls says why.
        let unpaired = await client(try fake(.new, paired: false).relay).problem()
        XCTAssertEqual(unpaired, "unauthorized")
    }

    // MARK: Deadlines and limits

    func testTrickleEndsAtTheTotalDeadline() async throws {
        let f = try fake(.new)
        f.handler = { _ in .trickle(0.1) }
        let t = RelayTransport(configuration: .ephemeral)
        let start = Date()
        let e = await failure { _ = try await t.load(URLRequest(url: f.url), firstAnswer: 1, total: 2, maxBytes: 4 << 20) } as? URLError
        XCTAssertEqual(e?.code, .timedOut)
        let took = Date().timeIntervalSince(start)
        XCTAssertGreaterThan(took, 1.5) // the headers came in time, so firstAnswer does not end it
        XCTAssertLessThan(took, 10)
    }

    func testNoAnswerEndsAtTheFirstDeadline() async throws {
        let f = try fake(.new)
        f.handler = { _ in .silent }
        let t = RelayTransport(configuration: .ephemeral)
        let start = Date()
        let e = await failure { _ = try await t.load(URLRequest(url: f.url), firstAnswer: 1, total: 20, maxBytes: 4 << 20) } as? URLError
        XCTAssertEqual(e?.code, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    /// A main URL that never ends its answer starts the fallback.
    func testTrickleFallsBackToLocal() async throws {
        let f = try fake(.new), main = try fake(.new)
        main.handler = { _ in .trickle(0.5) }
        var r = f.relay
        r.url = main.url
        r.localURL = f.url
        let total = RelayClient.totalTimeout
        defer { RelayClient.totalTimeout = total }
        XCTAssertLessThanOrEqual(total, 30)
        RelayClient.totalTimeout = 2
        let start = Date()
        _ = try await client(r, useLocal: true).pending()
        XCTAssertEqual(RelayClient.lastRoute(r.rk), .local)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func testTooLargeAnswerIsRefused() async throws {
        let f = try fake(.new)
        f.handler = { _ in .endless }
        let c = client(f.relay)
        for call in [{ _ = try await c.fetch("abc") }, { _ = try await c.pending() }] as [() async throws -> Void] {
            let e = await failure(call) as? RelayError
            XCTAssertTrue(e?.description.contains("answered with more than") == true, "\(String(describing: e))")
            XCTAssertEqual(e?.unreachable, false)
            XCTAssertEqual(e?.unsigned, true)
        }
    }

    /// Several requests, each with a full payload, are a valid list.
    func testLongListIsRead() async throws {
        let f = try fake(.new)
        var one = SignRequest(id: "abc", relay: "vm", rk: f.relay.rk, state: "pending", created: 0, expires: 0, key: "git", publicKey: "", data: "")
        one.payload = String(repeating: "A", count: 1_400_000)
        let list = String(decoding: try JSONEncoder().encode(["requests": Array(repeating: one, count: 6)]), as: UTF8.self)
        f.handler = { _ in .json(200, list) }
        let got = try await client(f.relay).pending()
        XCTAssertEqual(got.count, 6)
    }

    // MARK: Redirects

    func testRedirectIsNotFollowed() async throws {
        let f = try fake(.new), other = try fake(.new)
        for status in [301, 302, 307, 308] {
            f.handler = { _ in .raw(status, "", signature: nil, headers: ["Location": other.url.absoluteString + "/steal"]) }
            var r = f.relay
            r.localURL = other.url
            let e = await failure { try await client(r, useLocal: true).presence(active: true, keys: []) } as? RelayError
            XCTAssertEqual(e?.unsigned, true)
            XCTAssertEqual(e?.status, status)
            let p = await failure { _ = try await client(r).pair(code: "c", device: "d", apnsToken: "", apnsEnv: "", keys: [:], transportKey: Data()) } as? RelayError
            XCTAssertEqual(p?.unsigned, true)
        }
        XCTAssertEqual(other.calls.count, 0)
    }

    // MARK: Canceled calls

    func testCanceledCallSaysNothingAboutTheRoute() async throws {
        let f = try fake(.new), local = try fake(.new)
        f.handler = { _ in .silent }
        var r = f.relay
        r.localURL = local.url
        let c = client(r, useLocal: true)
        let t = Task { try await c.pending() }
        for _ in 0..<100 where f.calls.isEmpty { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(f.calls.count, 1)
        let start = Date()
        t.cancel()
        let e = await failure { _ = try await t.value }
        XCTAssertTrue(e is CancellationError, "\(String(describing: e))")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertEqual(c.routes().map(\.1), [.main, .local])
        XCTAssertEqual(local.calls.count, 0)
    }

    // MARK: Connections

    func testClientsShareOneConnection() async throws {
        let f = try fake(.new)
        for _ in 0..<5 { _ = try await client(f.relay).pending() }
        XCTAssertEqual(f.calls.map(\.connection), [1, 1, 1, 1, 1])
    }

    /// A relay that is off or too slow costs the other relays no new connection.
    func testBadRelayKeepsTheConnectionOfAnother() async throws {
        let good = try fake(.new), off = try fake(.new), slow = try fake(.new)
        off.stop()
        fakes.removeAll { $0 === off }
        slow.handler = { _ in .silent }
        for _ in 0..<3 {
            _ = try await client(good.relay).pending()
            let e = await failure { _ = try await client(off.relay).pending() } as? RelayError
            XCTAssertEqual(e?.unreachable, true)
            let late = await failure {
                _ = try await RelayTransport.shared.load(URLRequest(url: slow.url), firstAnswer: 0.2, total: 1, maxBytes: 100)
            } as? URLError
            XCTAssertEqual(late?.code, .timedOut)
        }
        XCTAssertEqual(good.calls.map(\.connection), [1, 1, 1])
        // The failed relay itself gets a new connection each time.
        XCTAssertEqual(slow.calls.map(\.connection), [1, 2, 3])
    }

    /// The relay closed the connection: the call goes again on the same URL, and the main URL
    /// is not marked as failed.
    func testBrokenConnectionIsTriedAgain() async throws {
        let f = try fake(.new), local = try fake(.new)
        var r = f.relay
        r.localURL = local.url
        let c = client(r, useLocal: true)
        var once = true
        f.handler = { _ in defer { once = false }; return once ? .hangUp : nil }
        _ = try await c.pending()
        XCTAssertEqual(f.versions, [2, 2])
        XCTAssertEqual(local.calls.count, 0)
        XCTAssertEqual(c.routes().map(\.1), [.main, .local])
    }

    /// The relay took the answer, but the connection broke before its reply.
    func testAnswerThatWentThroughBeforeTheBreak() async throws {
        // A new relay for each part: no pooled connection, so only RelayClient sends again.
        func relay() throws -> FakeRelay {
            let f = try fake(.new)
            let r = SignRequest(id: "abc", relay: "vm", rk: f.relay.rk, state: "approved", created: 0, expires: 0, key: "git", publicKey: "", data: "")
            let body = String(decoding: try JSONEncoder().encode(r), as: UTF8.self)
            var first = true
            f.handler = { _ in defer { first = false }; return first ? .hangUp : .json(409, body) }
            return f
        }
        let after = try await client(try relay().relay).answer("abc", approve: true, signature: Data("s".utf8))
        XCTAssertEqual(after.state, "approved")
        let denied = try relay().relay
        let e = await failure { _ = try await client(denied).answer("abc", approve: false) } as? RelayError
        XCTAssertEqual(e?.status, 409)
        XCTAssertEqual(e?.resent, true)
    }

    /// The one-time code goes out once.
    func testPairIsNotSentAgain() async throws {
        let f = try fake(.new)
        f.handler = { _ in .hangUp }
        let e = await failure { _ = try await client(f.relay).pair(code: "c", device: "d", apnsToken: "", apnsEnv: "", keys: [:], transportKey: Data()) } as? RelayError
        XCTAssertEqual(e?.unreachable, true)
        XCTAssertEqual(f.calls.count, 1)
    }
}
