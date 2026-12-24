import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// RelayClient against a fake relay on loopback: request signatures, pairing, what counts as a
/// success, deadlines, size limits, redirects, canceled calls, and connection reuse.
final class RelayClientTests: XCTestCase {
    let signer = FallbackTests.SoftSigner()
    var fakes: [FakeRelay] = []
    let saved = RelayClient.appVersion

    override func setUp() { RelayClient.resetRoutes() }

    override func tearDown() {
        RelayClient.appVersion = saved
        fakes.forEach { $0.stop() }
        fakes = []
    }

    func fake(paired: Bool = true) throws -> FakeRelay {
        let f = try FakeRelay(device: paired ? signer.key.publicKey : nil)
        fakes.append(f)
        return f
    }

    func client(_ r: Relay, useLocal: Bool = false) -> RelayClient { RelayClient(relay: r, signer: signer, useLocal: useLocal) }

    func failure(_ body: () async throws -> Void) async -> Error? {
        do { try await body() } catch { return error }
        return nil
    }

    func pair(_ f: FakeRelay) async throws -> RelayClient.PairResult {
        try await client(f.relay).pair(code: "c", device: "d", apnsToken: "", apnsEnv: "development",
                                       keys: ["git": "ecdsa-sha2-nistp256 AAAA git", "login": "ecdsa-sha2-nistp256 BBBB login"],
                                       transportKey: signer.publicPoint!)
    }

    // MARK: Request signatures

    func testCallsAreSignedWithTheVersion() async throws {
        let f = try fake()
        RelayClient.appVersion = "1.4.0+\(FakeRelay.commit)"
        _ = try await client(f.relay).pending()
        RelayClient.appVersion = "1.5.0+dev"
        try await client(f.relay).presence(active: true, keys: ["git"])
        XCTAssertEqual(f.calls.map(\.version), ["1.4.0+\(FakeRelay.commit)", "1.5.0+dev"])
    }

    /// A refused call is not sent in another form.
    func testUnpairedDeviceIsRefusedOnce() async throws {
        let f = try fake(paired: false)
        let e = await failure { _ = try await client(f.relay).pending() } as? RelayError
        XCTAssertEqual(e?.status, 401)
        XCTAssertEqual(e?.description, "unauthorized")
        XCTAssertEqual(f.calls.count, 1)
    }

    /// A relay with a newer protocol can refuse the signature. The text says what to update.
    func testNewerRelaySaysWhatToUpdate() async throws {
        let f = try fake()
        f.handler = { _ in .json(401, #"{"error":"unauthorized","protocol":2}"#) }
        let e = await failure { _ = try await client(f.relay).pending() } as? RelayError
        XCTAssertEqual(e?.description, "vm is newer than this app. Update Agent Sign on this device")
        XCTAssertEqual(e?.status, 401)
        f.handler = { _ in .json(401, #"{"error":"unauthorized","protocol":1}"#) }
        let same = await failure { _ = try await client(f.relay).pending() } as? RelayError
        XCTAssertEqual(same?.description, "unauthorized")
    }

    /// Any other error of a newer relay keeps its own cause.
    func testOtherErrorsOfANewerRelayKeepTheirCause() async throws {
        let f = try fake()
        let off = "automatic updates are off. On the relay's machine, run: sudo agent-sign-update enable"
        f.handler = { _ in .json(409, #"{"error":"\#(off)","protocol":2}"#) }
        let e = await failure { _ = try await client(f.relay).requestUpdate() } as? RelayError
        XCTAssertEqual(e?.description, off)
        XCTAssertEqual(e?.status, 409)
        // A 401 can also have a cause that is not the app.
        f.handler = { _ in .json(401, #"{"error":"this device's clock is wrong","protocol":2}"#) }
        let clock = await failure { _ = try await client(f.relay).pending() } as? RelayError
        XCTAssertEqual(clock?.description, "this device's clock is wrong")
        f.handler = { _ in .json(401, #"{"error":"bad pairing code","protocol":2}"#) }
        let p = await failure { _ = try await pair(f) } as? RelayError
        XCTAssertTrue(p?.description.hasPrefix("bad pairing code. Before") == true, "\(String(describing: p))")
    }

    /// The extension sets the version for each push, while a call for an earlier push reads it.
    func testVersionIsSetAndReadAtTheSameTime() {
        let versions = (0..<4).map { "1.4.\($0)+\(FakeRelay.commit)" }
        RelayClient.appVersion = versions[0]
        let bad = NSLock()
        var wrong: [String] = []
        DispatchQueue.concurrentPerform(iterations: 8) { t in
            for i in 0..<50_000 {
                if t < 2 { RelayClient.appVersion = "1.4.\(i % 4)+" + FakeRelay.commit; continue }
                let v = RelayClient.appVersion
                if !versions.contains(v) { bad.lock(); wrong.append(v); bad.unlock() }
            }
        }
        XCTAssertEqual(wrong, [])
    }

    // MARK: Pairing

    func testPairing() async throws {
        let f = try fake(paired: false)
        let res = try await pair(f)
        XCTAssertEqual(res.rk, f.relay.rk)
        XCTAssertEqual(f.pairedKey, signer.publicPoint)
        _ = try await client(f.relay).pending()
    }

    /// The attack: a proxy between the device and the relay puts its own key in the pairing. The
    /// relay takes it, and signs its answer with the key that the device pins.
    func testPairingWithSwappedKeysIsRefused() async throws {
        let evil = P256.Signing.PrivateKey().publicKey.x963Representation
        for field in ["transport_key", "keys", "device"] {
            let f = try fake(paired: false)
            f.proxy = { body in
                var b = (try! JSONSerialization.jsonObject(with: body)) as! [String: Any]
                b[field] = ["transport_key": evil.base64EncodedString(), "keys": ["git": "ecdsa-sha2-nistp256 CCCC git"], "device": "x"][field]
                return try! JSONSerialization.data(withJSONObject: b)
            }
            let e = await failure { _ = try await pair(f) } as? RelayError
            XCTAssertNotNil(f.pairedKey, "the relay did not take the pairing")
            if field == "transport_key" { XCTAssertEqual(f.pairedKey, evil) }
            XCTAssertTrue(e?.description.contains("run: sudo agent-sign unpair.") == true, "\(field): \(String(describing: e))")
        }
    }

    func testPairingNeedsTheHashOfItsBody() async throws {
        let f = try fake(paired: false)
        let rk = f.relay.rk
        for hash in ["", #","body_sha256":"""#, #","body_sha256":null"#, #","body_sha256":"\#(Data(repeating: 0, count: 32).hex)""#] {
            f.handler = { _ in .json(200, #"{"relay":"vm","rk":"\#(rk)"\#(hash)}"#) }
            let e = await failure { _ = try await pair(f) } as? RelayError
            XCTAssertTrue(e?.description.contains("did not confirm the keys") == true, "\(hash): \(String(describing: e))")
        }
    }

    /// The relay took the pairing, and it accepts the apps of the release before it.
    func testPairingWithANewerRelayIsKept() async throws {
        let f = try fake(paired: false)
        let rk = f.relay.rk
        f.handler = { c in .json(200, #"{"relay":"vm","rk":"\#(rk)","body_sha256":"\#(Data(SHA256.hash(data: c.body)).hex)","protocol":2}"#) }
        let res = try await pair(f)
        XCTAssertEqual(res.updateNotice, "vm is newer than this app. Update Agent Sign on this device")
        f.handler = nil
        let same = try await pair(f)
        XCTAssertNil(same.updateNotice)
    }

    /// A proxy can pair its own keys and then answer with an error, also one that the relay signed.
    func testFailedPairingSaysToLookAtTheDevices() async throws {
        let f = try fake(paired: false)
        for reply in [.hangUp, .json(401, #"{"error":"bad pairing code"}"#), .json(409, #"{"error":"Unpair it first, or pair under another name."}"#), .raw(502, "", signature: nil, headers: [:])] as [FakeRelay.Reply] {
            f.handler = { _ in reply }
            let e = await failure { _ = try await pair(f) } as? RelayError
            XCTAssertTrue(e?.description.hasSuffix("run: sudo agent-sign devices") == true, "\(String(describing: e))")
            XCTAssertFalse(e?.description.contains("..") == true, "\(String(describing: e))")
        }
    }

    // MARK: Status and updates

    func testStatus() async throws {
        let s = try await client(try fake().relay).status()
        XCTAssertEqual([s.version, s.commit, s.os], ["1.4.0", FakeRelay.commit, "linux"])
        XCTAssertEqual(s.started, 1_800_000_000)
        XCTAssertFalse(s.needsNewerApp)
        XCTAssertEqual(s.update, .init(mode: "on", state: "failed", target: FakeRelay.commit, error: "the build failed", checked: 1_800_000_100))
        XCTAssertEqual(s.devices, [.init(device: "iPhone", version: "1.3.0+\(FakeRelay.commit)", seen: 1_800_000_200), .init(device: "mac-desk")])
    }

    /// A relay of another release: more fields, other texts, and fields that are missing or odd.
    func testStatusOfAnotherRelease() async throws {
        let f = try fake()
        f.handler = { _ in .json(200, #"{"version":"3.0.0","protocol":2,"new":{"a":[1]},"update":{"mode":"weekly","state":"resting","error":null,"x":1},"devices":[{"device":"d","seen":"now","y":2}]}"#) }
        let s = try await client(f.relay).status()
        XCTAssertTrue(s.needsNewerApp)
        XCTAssertEqual(s.update, .init(mode: "weekly", state: "resting"))
        XCTAssertEqual(s.devices, [.init(device: "d")])
        f.handler = { _ in .json(200, #"{"version":"1.4.0"}"#) }
        let bare = try await client(f.relay).status()
        XCTAssertEqual(bare.protocolNumber, 1)
        XCTAssertEqual(bare.devices, [])
        f.handler = { _ in .json(200, #"{"requests":[]}"#) }
        let e = await failure { _ = try await client(f.relay).status() }
        XCTAssertNotNil(e)
    }

    func testRequestUpdate() async throws {
        let f = try fake()
        let u = try await client(f.relay).requestUpdate()
        XCTAssertEqual(u, .init(mode: "on", state: "checking"))
        XCTAssertEqual(f.calls.map(\.method), ["POST"])
        XCTAssertEqual(f.calls.map(\.path), ["/v1/update"])
        XCTAssertEqual(f.calls.map(\.body), [Data()])
        f.handler = { _ in .json(409, #"{"error":"updates are off"}"#) }
        let e = await failure { _ = try await client(f.relay).requestUpdate() } as? RelayError
        XCTAssertEqual(e?.status, 409)
        XCTAssertEqual(e?.description, "updates are off")
        f.handler = { _ in .json(200, #"{"ok":true}"#) }
        let odd = await failure { _ = try await client(f.relay).requestUpdate() }
        XCTAssertNotNil(odd)
    }

    // MARK: What counts as a success

    /// A signed error body that comes back with status 200 is still an error.
    func testSignedErrorWithStatus200IsAnError() async throws {
        let f = try fake()
        f.handler = { _ in .json(200, #"{"error":"unauthorized"}"#) }
        let c = client(f.relay)
        for call in [{ try await c.updateKeys(["git": "x"]) }, { try await c.sendToken("t", env: "production") },
                     { try await c.presence(active: true, keys: []) }, { try await c.removeDevice() }] as [() async throws -> Void] {
            let e = await failure(call) as? RelayError
            XCTAssertEqual(e?.description, "unauthorized")
        }
        XCTAssertEqual(f.calls.count, 4)
    }

    func testSuccessNeedsItsShape() async throws {
        let f = try fake()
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
        let f = try fake()
        try await client(f.relay).removeDevice()
        XCTAssertEqual(f.calls.map(\.method), ["DELETE"])
        XCTAssertEqual(f.calls.map(\.path), ["/v1/device"])
        XCTAssertEqual(f.calls.map(\.body), [Data()])
        let after = await failure { _ = try await client(f.relay).pending() } as? RelayError
        XCTAssertEqual(after?.status, 401)
    }

    /// An answer recorded earlier does not prove the key: each proof asks for a new path.
    func testRecordedAnswerDoesNotProveTheKey() async throws {
        let f = try fake(paired: false)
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
        let f = try fake()
        let good = await client(f.relay).problem()
        XCTAssertNil(good)
        let sig = f.signature("/v1/requests", #"{"requests":[]}"#)
        f.handler = { _ in .raw(200, #"{"requests":[]}"#, signature: sig, headers: [:]) }
        _ = try await client(f.relay).pending()
        let replayed = await client(f.relay).problem()
        XCTAssertNotNil(replayed)
        // A relay that does not take this device's calls says why.
        let unpaired = await client(try fake(paired: false).relay).problem()
        XCTAssertEqual(unpaired, "unauthorized")
    }

    // MARK: Deadlines and limits

    func testTrickleEndsAtTheTotalDeadline() async throws {
        let f = try fake()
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
        let f = try fake()
        f.handler = { _ in .silent }
        let t = RelayTransport(configuration: .ephemeral)
        let start = Date()
        let e = await failure { _ = try await t.load(URLRequest(url: f.url), firstAnswer: 1, total: 20, maxBytes: 4 << 20) } as? URLError
        XCTAssertEqual(e?.code, .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    /// A main URL that never ends its answer starts the fallback.
    func testTrickleFallsBackToLocal() async throws {
        let f = try fake(), main = try fake()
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
        let f = try fake()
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
        let f = try fake()
        var one = SignRequest(id: "abc", relay: "vm", rk: f.relay.rk, state: "pending", created: 0, expires: 0, key: "git", publicKey: "", data: "")
        one.payload = String(repeating: "A", count: 1_400_000)
        let list = String(decoding: try JSONEncoder().encode(["requests": Array(repeating: one, count: 6)]), as: UTF8.self)
        f.handler = { _ in .json(200, list) }
        let got = try await client(f.relay).pending()
        XCTAssertEqual(got.count, 6)
    }

    // MARK: Redirects

    func testRedirectIsNotFollowed() async throws {
        let f = try fake(), other = try fake()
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
        let f = try fake(), local = try fake()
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
        let f = try fake()
        for _ in 0..<5 { _ = try await client(f.relay).pending() }
        XCTAssertEqual(f.calls.map(\.connection), [1, 1, 1, 1, 1])
    }

    /// A relay that is off or too slow costs the other relays no new connection.
    func testBadRelayKeepsTheConnectionOfAnother() async throws {
        let good = try fake(), off = try fake(), slow = try fake()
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
        let f = try fake(), local = try fake()
        var r = f.relay
        r.localURL = local.url
        let c = client(r, useLocal: true)
        var once = true
        f.handler = { _ in defer { once = false }; return once ? .hangUp : nil }
        _ = try await c.pending()
        // On a Mac, URLSession sends a GET again by itself, with the used nonce. The relay refuses
        // that copy, so only calls with a fresh nonce count.
        XCTAssertEqual(f.calls.compactMap(\.version).count, 2)
        XCTAssertEqual(local.calls.count, 0)
        XCTAssertEqual(c.routes().map(\.1), [.main, .local])
    }

    /// The relay took the answer, but the connection broke before its reply.
    func testAnswerThatWentThroughBeforeTheBreak() async throws {
        // A new relay for each part: no pooled connection, so only RelayClient sends again.
        func relay() throws -> FakeRelay {
            let f = try fake()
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
        let f = try fake()
        f.handler = { _ in .hangUp }
        let e = await failure { _ = try await client(f.relay).pair(code: "c", device: "d", apnsToken: "", apnsEnv: "", keys: [:], transportKey: Data()) } as? RelayError
        XCTAssertEqual(e?.unreachable, true)
        XCTAssertEqual(f.calls.count, 1)
    }
}
