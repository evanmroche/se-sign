import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// Defaults in memory. A real suite leaves a file in ~/Library/Preferences, also when it is empty.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    override func object(forKey k: String) -> Any? { lock.withLock { values[k] } }
    override func data(forKey k: String) -> Data? { object(forKey: k) as? Data }
    override func string(forKey k: String) -> String? { object(forKey: k) as? String }
    override func stringArray(forKey k: String) -> [String]? { object(forKey: k) as? [String] }
    override func set(_ v: Any?, forKey k: String) { lock.withLock { values[k] = v } }
    override func removeObject(forKey k: String) { lock.withLock { values[k] = nil } }
}

/// The push from the relay's sealed bytes to the relay it belongs to, the notification keys, and
/// what the app tells each relay about its banners.
final class PushTests: XCTestCase {
    let signer = FallbackTests.SoftSigner()
    let topic = "com.example.agentsign"
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let app = AppBuild(channel: "testflight", build: "1234.0", ends: 1_807_776_000)
    var fakes: [FakeRelay] = []
    /// The keychain items, by account.
    var items: [String: [String: Any]] = [:]
    /// What the keychain answers in place of the items.
    var broken: OSStatus?
    /// The same, only for the data of one item.
    var brokenData: OSStatus?

    override func setUpWithError() throws {
        RelayClient.resetRoutes()
        Store.testDefaults = try XCTUnwrap(MemoryDefaults(suiteName: nil))
        func account(_ q: CFDictionary) -> String { (q as! [String: Any])[kSecAttrAccount as String] as! String }
        Keys.copyMatching = { [unowned self] q, out in
            let d = q as! [String: Any]
            XCTAssertEqual(d[kSecClass as String] as? String, kSecClassGenericPassword as String)
            if let broken { return broken }
            let data = d[kSecReturnData as String] as? Bool == true
            guard d[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String else {
                XCTAssertTrue(data)
                if let brokenData { return brokenData }
                guard let item = items[account(q)] else { return errSecItemNotFound }
                out?.pointee = item[kSecValueData as String] as! Data as CFTypeRef
                return errSecSuccess
            }
            // Apple does not allow the data of all passwords in one query.
            if data { return errSecParam }
            out?.pointee = items.values.map { $0.filter { $0.key != kSecValueData as String } } as CFTypeRef
            return items.isEmpty ? errSecItemNotFound : errSecSuccess
        }
        Keys.addItem = { [unowned self] q, _ in
            if let broken { return broken }
            items[account(q)] = (q as! [String: Any])
            return errSecSuccess
        }
        Keys.updateItem = { [unowned self] q, change in
            if let broken { return broken }
            guard items[account(q)] != nil else { return errSecItemNotFound }
            items[account(q)]!.merge(change as! [String: Any]) { $1 }
            return errSecSuccess
        }
        Keys.deleteItem = { [unowned self] q in items.removeValue(forKey: account(q)) == nil ? errSecItemNotFound : errSecSuccess }
    }

    override func tearDown() {
        Store.testDefaults = nil
        Keys.copyMatching = SecItemCopyMatching
        Keys.addItem = SecItemAdd
        Keys.updateItem = SecItemUpdate
        Keys.deleteItem = SecItemDelete
        fakes.forEach { $0.stop() }
        fakes = []
    }

    func relay(_ name: String) -> Relay {
        Relay(name: name, url: URL(string: "https://\(name).example.com")!, key: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64URL)
    }

    /// The push of a relay, as `relay/internal/pushwire` seals it.
    func sealed(_ rk: String, _ key: Data, op: String = "new", exp: Int = 1_800_000_060) throws -> [AnyHashable: Any] {
        let text = #"{"v":1,"op":"\#(op)","rid":"abcdefghijklmnopqrstuv","rk":"\#(rk)","exp":\#(exp)}"#
        let box = try AES.GCM.seal(Data(text.utf8) + Data(repeating: 0x20, count: 128 - text.utf8.count),
                                   using: SymmetricKey(data: key), authenticating: Data("agent-sign-push-blob-v1".utf8))
        return ["aps": ["mutable-content": 1], "b": box.combined!.base64EncodedString()]
    }

    let rid = "abcdefghijklmnopqrstuv"

    // MARK: The sealed part

    /// The same file as the Go tests of the relay.
    func testVectors() throws {
        struct Vectors: Decodable {
            struct Want: Decodable { var op, rid, rk: String; var exp: Int }
            struct Case: Decodable { var name: String; var key, blob: Data; var want: Want? }
            var good, bad: [Case]
        }
        // The Linux harness puts the package at another depth.
        var dir = URL(fileURLWithPath: #filePath), file = dir
        repeat {
            dir.deleteLastPathComponent()
            file = dir.appendingPathComponent("relay/internal/pushwire/testdata/blob.json")
        } while dir.path != "/" && !FileManager.default.fileExists(atPath: file.path)
        let v = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file))
        XCTAssertGreaterThanOrEqual(v.good.count, 2)
        XCTAssertGreaterThanOrEqual(v.bad.count, 9)
        for c in v.good {
            let w = try XCTUnwrap(c.want)
            XCTAssertEqual(PushWire.unseal(c.blob, key: c.key), .init(rid: w.rid, rk: w.rk, exp: w.exp, end: w.op == "end"), c.name)
        }
        for c in v.bad { XCTAssertNil(PushWire.unseal(c.blob, key: c.key), c.name) }
    }

    func testOpensThePushOfEachPairedRelay() throws {
        let a = relay("a"), b = relay("b")
        Store.relays = [a, b]
        let ka = try XCTUnwrap(NotifyKeys.current(a.rk)), kb = try XCTUnwrap(NotifyKeys.current(b.rk))
        XCTAssertNotEqual(ka, kb)
        XCTAssertEqual(ka.count, 32)
        XCTAssertEqual(PushWire.open(try sealed(a.rk, ka)), .request(a, rid: rid, exp: 1_800_000_060))
        XCTAssertEqual(PushWire.open(try sealed(b.rk, kb)), .request(b, rid: rid, exp: 1_800_000_060))
        XCTAssertEqual(PushWire.open(try sealed(b.rk, kb, op: "end")), .ended(b, rid: rid))
        // A relay cannot speak for another one.
        XCTAssertEqual(PushWire.open(try sealed(b.rk, ka)), .unknown)
        XCTAssertEqual(PushWire.open(try sealed(a.rk, Data(repeating: 1, count: 32))), .unknown)
        // Beside a sealed part, nothing else counts.
        var mixed = try sealed(a.rk, Data(repeating: 1, count: 32))
        mixed["rid"] = rid
        mixed["rk"] = a.rk
        XCTAssertEqual(PushWire.open(mixed), .unknown)
        for b in ["", "no base64", 5] as [Any] { XCTAssertEqual(PushWire.open(["b": b]), .unknown) }
        // The key is still there, but the relay was forgotten.
        Store.forget(b)
        XCTAssertEqual(PushWire.open(try sealed(b.rk, kb)), .unknown)
    }

    /// TestFlight can install the new app while nobody opens it: no notification key, no record.
    func testTheOldFormStillOpens() {
        let a = relay("a")
        Store.relays = [a]
        XCTAssertEqual(PushWire.open(["rid": rid, "rk": a.rk, "exp": 1_800_000_060]), .request(a, rid: rid, exp: 1_800_000_060))
        XCTAssertEqual(PushWire.open(["rid": rid, "rk": a.rk]), .request(a, rid: rid, exp: nil))
        XCTAssertEqual(PushWire.open(["clear": rid, "rk": a.rk]), .ended(a, rid: rid))
        XCTAssertEqual(PushWire.open(["rid": rid, "rk": "0011223344556677"]), .unknown)
        XCTAssertEqual(PushWire.open(["rid": rid]), .empty)
        XCTAssertEqual(PushWire.open([:]), .empty)
        // It needs no keychain.
        broken = errSecInteractionNotAllowed
        XCTAssertEqual(PushWire.open(["rid": rid, "rk": a.rk]), .request(a, rid: rid, exp: nil))
    }

    /// Before the first unlock after a start, no answer may say "not from a paired relay".
    func testWhatCannotBeReadIsNotUnknown() throws {
        let a = relay("a")
        Store.relays = [a]
        let push = try sealed(a.rk, XCTUnwrap(NotifyKeys.current(a.rk)))
        broken = errSecInteractionNotAllowed
        XCTAssertEqual(PushWire.open(push), .unreadable)
        broken = nil
        // The relay has a key that the keychain does not show.
        Store.setPushSent(PushSent(token: "aa", env: "production", key: "k", app: nil, at: now), a.rk)
        items = [:]
        XCTAssertEqual(PushWire.open(push), .unreadable)
        // The relays cannot be read.
        Store.testDefaults?.removeObject(forKey: "relays")
        XCTAssertEqual(PushWire.open(push), .unreadable)
        XCTAssertEqual(PushWire.open(["rid": rid, "rk": a.rk]), .unreadable)
        Store.relays = []
        XCTAssertEqual(PushWire.open(push), .unknown)
    }

    /// What `Banners` reads, also from a push that the service extension did not see.
    func testFieldsOfADeliveredBanner() throws {
        let key = Data(repeating: 7, count: 32)
        XCTAssertEqual(PushWire.fields(try sealed("ab", key), keys: ["ab": [key]]), .init(rid: rid, rk: "ab", exp: 1_800_000_060))
        XCTAssertNil(PushWire.fields(try sealed("ab", key), keys: [:]))
        XCTAssertEqual(PushWire.fields(["rid": rid, "rk": "ab", "exp": 5], keys: [:]), .init(rid: rid, rk: "ab", exp: 5))
    }

    /// The banner of an opened push needs no key, also after the owner forgot the relay.
    func testTheBannerHasTheOldForm() throws {
        let a = relay("a")
        Store.relays = [a]
        var push = try sealed(a.rk, XCTUnwrap(NotifyKeys.current(a.rk)))
        push["signed"] = "kept"
        guard case .request(let r, let id, let exp) = PushWire.open(push) else { return XCTFail("not opened") }
        let banner = PushWire.banner(push, relay: r, rid: id, exp: exp)
        XCTAssertNil(banner["b"])
        XCTAssertNotNil(banner["aps"])
        XCTAssertEqual(banner["signed"] as? String, "kept")
        broken = errSecInteractionNotAllowed
        XCTAssertEqual(PushWire.open(banner), .request(a, rid: rid, exp: 1_800_000_060))
        Store.forget(a)
        XCTAssertEqual(PushWire.fields(banner, keys: [:]), .init(rid: rid, rk: a.rk, exp: 1_800_000_060))
        // The old form without an end stays without one.
        XCTAssertNil(PushWire.banner(["rid": rid, "rk": a.rk], relay: a, rid: rid, exp: nil)["exp"])
    }

    // MARK: Notification keys

    func testKeychainItem() throws {
        let k = try XCTUnwrap(NotifyKeys.current("ab"))
        XCTAssertEqual(try NotifyKeys.current("ab"), k)
        let item = try XCTUnwrap(items["ab"])
        XCTAssertEqual(item[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(item[kSecAttrAccessGroup as String] as? String, Keys.keychainGroup)
        XCTAssertNil(item[kSecAttrSynchronizable as String])
        broken = errSecInteractionNotAllowed
        XCTAssertThrowsError(try NotifyKeys.current("ab"))
        XCTAssertThrowsError(try NotifyKeys.renew("ab"))
        broken = nil
        brokenData = errSecInteractionNotAllowed
        XCTAssertThrowsError(try NotifyKeys.all())
        brokenData = errSecItemNotFound // deleted after the list
        XCTAssertEqual(try NotifyKeys.all(), [:])
        brokenData = nil
        XCTAssertEqual(try NotifyKeys.current("ab"), k)
    }

    func testKeyLimit() throws {
        for i in 0..<NotifyKeys.limit { XCTAssertNotNil(try NotifyKeys.current("r\(i)")) }
        XCTAssertNil(try NotifyKeys.current("more"))
        XCTAssertNotNil(try NotifyKeys.current("r3"))
        try NotifyKeys.keepOnly(["r3", "r4"])
        XCTAssertEqual(try NotifyKeys.all().keys.sorted(), ["r3", "r4"])
        XCTAssertNotNil(try NotifyKeys.current("more"))
    }

    // MARK: What each relay gets

    /// A relay of this release. It keeps what the phone sends, and says how it sends banners.
    final class PushRelay {
        let fake: FakeRelay
        var push: String?
        init(_ f: FakeRelay, push: String?) {
            fake = f
            self.push = push
            f.handler = { [unowned self] c in
                guard c.path == "/v1/status", let p = self.push else { return nil }
                return .json(200, #"{"version":"1.4.0","push":\#(p)}"#)
            }
        }
        /// The bodies of the token calls.
        var sent: [[String: Any]] {
            fake.calls.filter { $0.path == "/v1/token" }.map { (try? JSONSerialization.jsonObject(with: $0.body)) as? [String: Any] ?? [:] }
        }
    }

    func direct(_ state: String = "ok") -> String { #"{"mode":"direct","topic":"\#(topic)","state":"\#(state)","error":""}"# }

    func pushRelay(_ push: String?) throws -> PushRelay {
        let f = try FakeRelay(device: signer.key.publicKey)
        fakes.append(f)
        Store.save(f.relay)
        return PushRelay(f, push: push)
    }

    func sync(_ r: PushRelay, app: AppBuild? = nil, after: TimeInterval = 0) async throws {
        Store.setBanners(true, r.fake.relay.rk)
        let c = RelayClient(relay: r.fake.relay, signer: signer)
        try await c.syncPush(c.status().push, app: app, topic: topic, now: now + after)
    }

    /// A relay ignores a field that it does not know, and answers ok. So the key counts only when
    /// the relay says that it seals.
    func testAnOlderRelayGetsTheTokenAndLaterTheKey() async throws {
        let r = try pushRelay(nil)
        Store.apnsToken = "aa"
        try await sync(r, app: app)
        try await sync(r, app: app)
        XCTAssertEqual(r.sent as NSArray, [["apns_token": "aa", "apns_env": "development"]] as NSArray)
        XCTAssertTrue(items.isEmpty)
        // The relay is updated. It has the address and no key.
        r.push = direct()
        try await sync(r, app: app)
        try await sync(r, app: app)
        XCTAssertEqual(r.sent.count, 2)
        let key = try XCTUnwrap(NotifyKeys.current(r.fake.relay.rk))
        XCTAssertEqual(r.sent[1] as NSDictionary, ["apns_token": "aa", "apns_env": "development", "notify_key": key.base64EncodedString(),
                                                   "app": ["channel": "testflight", "build": "1234.0", "ends": 1_807_776_000] as [String: Any]] as NSDictionary)
        // The relay goes back to the older release, and comes again.
        r.push = nil
        try await sync(r, app: app)
        r.push = direct()
        try await sync(r, app: app)
        XCTAssertEqual(r.sent.map { $0["notify_key"] != nil }, [false, true, false, true])
    }

    func testEachChangeIsSentOnce() async throws {
        let r = try pushRelay(direct())
        Store.apnsToken = "aa"
        try await sync(r, app: app)
        Store.apnsToken = "bb"
        try await sync(r, app: app)
        var next = app
        next.build = "1300.0"
        try await sync(r, app: next)
        next.channel = "appstore"
        try await sync(r, app: next)
        try await sync(r, app: next)
        XCTAssertEqual(r.sent.map { $0["apns_token"] as? String }, ["aa", "bb", "bb", "bb"])
        // The same token, sent for another environment.
        var old = try XCTUnwrap(Store.pushSent(r.fake.relay.rk))
        old.env = "production"
        Store.setPushSent(old, r.fake.relay.rk)
        try await sync(r, app: next)
        XCTAssertEqual(r.sent.count, 5)
        XCTAssertEqual(r.sent[4]["apns_env"] as? String, "development")
    }

    func testADroppedAddressReturns() async throws {
        let r = try pushRelay(direct())
        Store.apnsToken = "aa"
        try await sync(r)
        r.push = direct("failing")
        try await sync(r, after: 3600)
        XCTAssertEqual(r.sent.count, 1)
        r.push = direct("no_address")
        try await sync(r, after: 599)
        XCTAssertEqual(r.sent.count, 1)
        try await sync(r, after: 600)
        try await sync(r, after: 700)
        XCTAssertEqual(r.sent.count, 2)
        // The clock was set back.
        try await sync(r, after: -5)
        XCTAssertEqual(r.sent.count, 3)
    }

    /// Only a relay that sends to this app itself gets the address.
    func testNoAddressForAnotherWay() async throws {
        Store.apnsToken = "aa"
        for push in [#"{"mode":"off","state":"off"}"#, #"{"mode":"gateway","host":"push.example.com","state":"no_address"}"#,
                     #"{"mode":"direct","topic":"com.example.other","state":"no_address"}"#, #"{"mode":"direct","state":"no_address"}"#, "{}"] {
            let r = try pushRelay(push)
            try await sync(r, app: app)
            try await sync(r, app: app, after: 3600)
            XCTAssertEqual(r.sent.count, 1, push)
            XCTAssertEqual(r.sent[0]["apns_token"] as? String, "", push)
            XCTAssertNil(r.sent[0]["notify_key"], push)
            XCTAssertNotNil(r.sent[0]["app"], push)
        }
    }

    /// A token from the build for the other push environment does not work with this build.
    func testATokenBelongsToItsEnvironment() async throws {
        let r = try pushRelay(direct())
        Store.testDefaults?.set("aa", forKey: "apnsToken") // from before the environment was kept
        XCTAssertNil(Store.apnsToken)
        Store.apnsToken = "aa"
        XCTAssertEqual(Store.apnsToken, "aa")
        Store.testDefaults?.set("production", forKey: "apnsTokenEnv")
        XCTAssertNil(Store.apnsToken)
        // The address on the relay stays until iOS gives the new one.
        try await sync(r, app: app)
        let old = try pushRelay(nil)
        try await sync(old, app: app)
        XCTAssertTrue(r.sent.isEmpty && old.sent.isEmpty)
        // An empty address would say that the owner wants no banners.
        r.push = direct("no_address")
        try await sync(r, app: app)
        XCTAssertTrue(r.sent.isEmpty)
        Store.apnsToken = "bb"
        try await sync(r, app: app)
        XCTAssertEqual(r.sent.map { $0["apns_token"] as? String }, ["bb"])
        XCTAssertNotNil(r.sent[0]["app"])
    }

    func testOnlyWhatTheRelayTookIsRecorded() async throws {
        let r = try pushRelay(direct())
        Store.apnsToken = "aa"
        let status = r.fake.handler
        r.fake.handler = { c in
            // The token changes while the call is under way.
            if c.path == "/v1/token" { Store.apnsToken = "bb"; return .json(409, #"{"error":"no"}"#) }
            return status?(c)
        }
        do { try await sync(r); XCTFail("a refused token") } catch {}
        XCTAssertNil(Store.pushSent(r.fake.relay.rk))
        Store.apnsToken = "aa"
        r.fake.handler = { c in
            if c.path == "/v1/token" { Store.apnsToken = "bb" }
            return status?(c)
        }
        try await sync(r)
        XCTAssertEqual(Store.pushSent(r.fake.relay.rk)?.token, "aa")
        try await sync(r)
        XCTAssertEqual(r.sent.map { $0["apns_token"] as? String }, ["aa", "aa", "bb"])
        // No key: the relay keeps what it has.
        items = [:]
        broken = errSecInteractionNotAllowed
        do { try await sync(r); XCTFail("sent without a key") } catch {}
        XCTAssertEqual(r.sent.count, 3)
        // The owner forgets the relay while the status is under way.
        broken = nil
        Store.forget(r.fake.relay)
        try await sync(r)
        XCTAssertEqual(r.sent.count, 3)
        XCTAssertTrue(items.isEmpty)
    }

    /// The pairing took the address off the relay, so the answer to the call before it says nothing.
    func testAPairingDuringTheTokenCall() async throws {
        for push in [direct("no_address"), nil] {
            let r = try pushRelay(push), rk = r.fake.relay.rk, status = r.fake.handler
            Store.apnsToken = "aa"
            r.fake.handler = { c in
                if c.path == "/v1/token" { RelayClient.forgetPush(rk) }
                return status?(c)
            }
            try await sync(r)
            XCTAssertNil(Store.pushSent(rk))
            r.fake.handler = status
            try await sync(r, after: 1)
            try await sync(r, after: 599)
            XCTAssertEqual(r.sent.count, 2, push ?? "older relay")
        }
    }

    /// An app from before notification keys sends its token only when `tokenSent` differs. It must
    /// send it, because that takes the key off the relay. Then this app must send the key again.
    func testAnOlderAppAndBack() async throws {
        func older() -> [String: String] {
            (Store.testDefaults?.data(forKey: "tokenSent")).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        }
        func olderSends(_ rks: [String]) throws {
            Store.testDefaults?.set(try JSONEncoder().encode(Dictionary(uniqueKeysWithValues: rks.map { ($0, "aa") })), forKey: "tokenSent")
        }
        let a = try pushRelay(direct()), b = try pushRelay(direct())
        let rks = [a.fake.relay.rk, b.fake.relay.rk]
        Store.apnsToken = "aa"
        for n in 1...2 {
            try olderSends(rks)
            try await sync(a)
            XCTAssertEqual(older(), [rks[1]: "aa"]) // b was not reached yet
            try await sync(b)
            XCTAssertEqual(older(), [:])
            try await sync(a)
            try await sync(b)
            for r in [a, b] {
                XCTAssertEqual(r.sent.count, n)
                XCTAssertNotNil(r.sent.last?["notify_key"])
            }
        }
        // A pairing takes the address off the relay too.
        try olderSends(rks)
        RelayClient.forgetPush(rks[0])
        XCTAssertEqual(older(), [rks[1]: "aa"])
    }

    /// After a new pairing, a push that the relay sealed before it still opens.
    func testKeyChangeWithAPushUnderWay() async throws {
        let r = try pushRelay(direct()), relay = try XCTUnwrap(Store.relays.first)
        Store.apnsToken = "aa"
        // Never sent: there is nothing to replace.
        let first = try XCTUnwrap(NotifyKeys.current(relay.rk))
        RelayClient.forgetPush(relay.rk)
        XCTAssertEqual(try NotifyKeys.current(relay.rk), first)
        try await sync(r)
        let before = try sealed(relay.rk, first)

        RelayClient.forgetPush(relay.rk)
        let second = try XCTUnwrap(NotifyKeys.current(relay.rk))
        XCTAssertNotEqual(second, first)
        r.push = direct("no_address")
        try await sync(r, after: 1) // at once, not after 10 minutes
        XCTAssertEqual(r.sent.map { $0["notify_key"] as? String }, [first.base64EncodedString(), second.base64EncodedString()])
        r.push = direct()
        XCTAssertEqual(PushWire.open(try sealed(relay.rk, second)), .request(relay, rid: rid, exp: 1_800_000_060))
        try await sync(r, after: 86400)
        XCTAssertEqual(PushWire.open(before), .request(relay, rid: rid, exp: 1_800_000_060))
        try await sync(r, after: 86401)
        XCTAssertEqual(PushWire.open(before), .unknown)
        XCTAssertEqual(PushWire.open(try sealed(relay.rk, second)), .request(relay, rid: rid, exp: 1_800_000_060))

        Store.forget(relay)
        RelayClient.forgetPush(relay.rk)
        XCTAssertTrue(items.isEmpty)
        XCTAssertNil(Store.pushSent(relay.rk))
    }

    // MARK: What the relay says

    func testPushStateAfterAPairing() throws {
        func push(_ json: String) throws -> RelayStatus.Push? {
            let pair = try JSONDecoder().decode(RelayClient.PairResult.self, from: Data(#"{"relay":"vm","rk":"ab","body_sha256":"","protocol":1\#(json)}"#.utf8))
            let status = try JSONDecoder().decode(RelayStatus.self, from: Data(#"{"version":"1.4.0"\#(json)}"#.utf8))
            XCTAssertEqual(pair.push, status.push)
            return status.push
        }
        let ok = try XCTUnwrap(push(#","push":\#(direct("no_address"))"#))
        XCTAssertEqual([ok.mode, ok.topic, ok.state], ["direct", topic, "no_address"])
        XCTAssertNil(RelayStatus.Push.notice(ok, relay: "vm", app: topic))
        let other = try XCTUnwrap(RelayStatus.Push.notice(ok, relay: "vm", app: "com.example.other"))
        XCTAssertTrue(other.hasPrefix("vm cannot send banners"), other)
        let off = try XCTUnwrap(push(#","push":{"mode":"off","state":"off"}"#))
        XCTAssertNotNil(RelayStatus.Push.notice(off, relay: "vm", app: topic))
        for old in ["", #","push":null"#] {
            XCTAssertNil(try push(old))
            XCTAssertEqual(RelayStatus.Push.notice(try push(old), relay: "vm", app: topic)?.hasPrefix("Update vm."), true)
        }
    }

    // MARK: The build

    func testAppBuild() async throws {
        let plist = #"<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>ExpirationDate</key><date>2027-01-15T08:00:00Z</date></dict></plist>"#
        let info: [String: Any] = ["CFBundleVersion": "1234.0", "AgentSignBuilt": "1800000000"]
        var asked = 0
        func ask(_ info: [String: Any], profile: Data? = nil, _ answer: Result<Bool, Error>) async -> Bool {
            await AppBuild.askChannel(info: info, profile: profile) { asked += 1; return try answer.get() }
        }
        // From Xcode: Apple is not asked.
        let profile = Data([0x30, 0x80]) + Data(plist.utf8) + Data([0, 0])
        var new = await ask(info, profile: profile, .success(true))
        XCTAssertFalse(new)
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(AppBuild.make(info: info, profile: profile), AppBuild(channel: "xcode", build: "1234.0", ends: 1_800_000_000))
        XCTAssertEqual(AppBuild.make(info: info, profile: Data()), AppBuild(channel: "xcode", build: "1234.0", ends: nil))
        // Nobody asked yet, then one question for each build.
        XCTAssertNil(AppBuild.make(info: info, profile: nil))
        new = await ask(info, .success(false))
        XCTAssertTrue(new)
        new = await ask(info, .success(true))
        XCTAssertFalse(new)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(AppBuild.make(info: info, profile: nil), AppBuild(channel: "testflight", build: "1234.0", ends: 1_807_776_000))
        let next = ["CFBundleVersion": "1235.0"]
        XCTAssertNil(AppBuild.make(info: next, profile: nil))
        _ = await ask(next, .success(true))
        XCTAssertEqual(AppBuild.make(info: next, profile: nil), AppBuild(channel: "appstore", build: "1235.0", ends: nil))
        let last = ["CFBundleVersion": "1236.1", "AgentSignBuilt": "0"]
        _ = await ask(last, .failure(CancellationError()))
        XCTAssertEqual(AppBuild.make(info: last, profile: nil), AppBuild(channel: "testflight", build: "1236.1", ends: nil))
        // A build without a number says nothing: the relay would refuse the whole call.
        asked = 0
        for bad in ["1", "0.1", "12.34567", "1234.0\n", "a.1", ""] {
            XCTAssertNil(AppBuild.make(info: ["CFBundleVersion": bad], profile: Data()), bad)
            new = await ask(["CFBundleVersion": bad], .success(true))
            XCTAssertFalse(new, bad)
        }
        XCTAssertEqual(asked, 0)
    }

    /// The token does not wait for the channel. The build follows when Apple answered.
    func testTheTokenGoesBeforeTheChannel() async throws {
        let r = try pushRelay(direct())
        Store.apnsToken = "aa"
        try await sync(r, app: nil)
        try await sync(r, app: app)
        XCTAssertEqual(r.sent.map { $0["app"] != nil }, [false, true])
        XCTAssertEqual(r.sent[0]["apns_token"] as? String, "aa")
        XCTAssertNotNil(r.sent[0]["notify_key"])
    }

    func testLocalNetworkHint() {
        XCTAssertTrue(RelayClient.localNetworkHint(URLError(.notConnectedToInternet)).contains("Settings, Agent Sign, Local Network"))
        XCTAssertEqual(RelayClient.localNetworkHint(URLError(.timedOut)), "")
    }
}
