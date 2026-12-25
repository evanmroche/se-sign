#if os(macOS)
import AgentSignCore
import CryptoKit
import Foundation
import LocalAuthentication
import XCTest
@testable import AgentSignDeskUI
@testable import agent_sign_desk

/// Skips the rest of a test while the screen of this Mac is locked. The upload key is made only on an
/// unlocked Mac (kSecAttrAccessibleWhenUnlockedThisDeviceOnly), so a test cannot make one then.
func skipIfScreenLocked() throws {
    let r = UpdateWorker.run("/usr/sbin/ioreg", ["-n", "Root", "-d1", "-a"], timeout: 10)
    let root = try PropertyListSerialization.propertyList(from: Data(r.output.utf8), format: nil) as? [String: Any]
    try XCTSkipIf(root?["IOConsoleLocked"] as? Bool == true, "the screen is locked, so the Secure Enclave makes no upload key")
}

/// The way through TestFlight: the setting, the plan, the questions to Apple, and the key box.
final class PhoneDeliveryTests: XCTestCase {
    typealias Plan = FleetPlan
    private let old = String(repeating: "a", count: 40), new = String(repeating: "b", count: 40)
    private var t: Plan.Target { .init(commit: new, release: "1.5.0") }
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private var r = Plan.Rollout()
    private var d = PhoneDelivery(channel: .testflight, upload: .ask)
    private var dir = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-sign-phone-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func phone(_ standing: Plan.Standing = .behind, channel: String? = "testflight", build: String? = "1.0", days: Double = 80, uploaded: Plan.Standing = .unknown) -> Plan.Seen {
        .init(id: Plan.phoneID, name: "iPhone", kind: .phone, version: "1.4.0+\(old)", standing: standing, channel: channel, build: build,
              ends: now + days * 86400, uploaded: uploaded)
    }
    @discardableResult
    private func step(_ s: Plan.Seen, may: Bool = true, after: TimeInterval = 5) -> Plan.Action? {
        now += after
        let a = Plan.step(&r, target: t, seen: [s], automatic: may, delivery: d, running: [], now: now)
        XCTAssertLessThanOrEqual(a.count, 1)
        return a.first
    }
    private func apply(_ o: Plan.Outcome, _ a: Plan.Action) { Plan.apply(o, of: a, for: t, to: &r, now: now) }
    private var part: Plan.Part { r.parts[0] }
    private var built: Plan.Build { .init(commit: new, path: "", release: "1.5.0", ipa: "/x.ipa", number: "7.0", sha256: "h", built: Date(timeIntervalSince1970: 1_800_000_000)) }
    private func upload(_ o: Plan.Outcome) {
        r = .init()
        step(phone())
        apply(.built(built), .archivePhone)
        XCTAssertTrue(Plan.sendPhone(&r, d))
        XCTAssertEqual(step(phone()), .uploadPhone(built))
        Plan.began(.uploadPhone(built), .sending, in: &r, now: now)
        apply(o, .uploadPhone(built))
    }

    // MARK: The setting

    func testSetting() throws {
        XCTAssertEqual(PhoneDelivery.load(dir), PhoneDelivery())
        XCTAssertEqual(PhoneDelivery().channel, .xcode)
        d.keyID = "K"
        try d.save(dir)
        XCTAssertEqual(PhoneDelivery.load(dir), d)
        let url = PhoneDelivery.url(dir)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]).keys.sorted()
        XCTAssertEqual(keys, ["channel", "consent", "consent_text", "issuer", "key_id", "upload"])
        // What it cannot read starts nothing, also not the way with Xcode, and it stays on the disk.
        for bad in [#"{"channel":"new"}"#, #"{"channel":"testflight","upload":"later"}"#, "{}", "", #"{"channel":"testflight","consent":"x"}"#] {
            try Data(bad.utf8).write(to: url)
            let p = PhoneDelivery.load(dir), key = UploadKey(dir: dir)
            XCTAssertFalse(p.readable, bad)
            XCTAssertThrowsError(try p.save(dir))
            XCTAssertThrowsError(try key.add(P256.Signing.PrivateKey().pemRepresentation, id: "2X9R4HXF34", issuer: UUID().uuidString))
            XCTAssertFalse(key.exists)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), bad)
        }
        // A folder with the name cannot be read either.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        XCTAssertFalse(PhoneDelivery.load(dir).readable)
        try FileManager.default.removeItem(at: url)
        try Data(#"{"channel":"testflight"}"#.utf8).write(to: url)
        XCTAssertEqual(PhoneDelivery.load(dir), PhoneDelivery(channel: .testflight, consentText: 0))
        try Data(#"{"channel":"testflight","upload":"auto","consent":5}"#.utf8).write(to: url)
        XCTAssertFalse(PhoneDelivery.load(dir).auto, "no text, no consent")
        XCTAssertFalse(PhoneDelivery(upload: .auto).auto, "no consent")
        XCTAssertTrue(PhoneDelivery(upload: .auto, consent: 1).auto)
        XCTAssertFalse(PhoneDelivery(upload: .auto, consent: 1, consentText: 0).auto, "consent to another text")
        XCTAssertFalse(PhoneDelivery(upload: .ask, consent: 1).auto)
    }

    func testBuildNumber() {
        XCTAssertEqual(PhoneDelivery.number(commits: 1234, after: nil), "1234.0")
        XCTAssertEqual(PhoneDelivery.number(commits: 1234, after: "1233.5"), "1234.0")
        XCTAssertEqual(PhoneDelivery.number(commits: 1234, after: "1234.9"), "1234.10")
        XCTAssertEqual(PhoneDelivery.number(commits: 1234, after: "x"), "1234.0")
    }

    func testTheBuiltAppMustBeTheTarget() {
        let made = PhoneDelivery.Made(version: "1.5.0", build: "7.0", commit: new, release: "1.5.0", bundle: "b", sha256: "AB")
        let info = ["CFBundleShortVersionString": "1.5.0", "CFBundleVersion": "7.0", "AgentSignRelease": "1.5.0", "AgentSignCommit": new, "CFBundleIdentifier": "b"]
        func wrong(_ m: PhoneDelivery.Made, _ i: [String: Any], _ hash: String = "ab") -> String? {
            PhoneDelivery.wrong(m, info: i, hash: hash, target: t, number: "7.0", bundle: "b")
        }
        XCTAssertNil(wrong(made, info))
        XCTAssertNotNil(wrong(made, info, "ac"))
        for k in info.keys {
            var i = info
            i[k] = "x"
            XCTAssertNotNil(wrong(made, i), k)
            i[k] = nil
            XCTAssertNotNil(wrong(made, i), k)
        }
        for k in [\PhoneDelivery.Made.version, \.build, \.commit, \.release, \.bundle] {
            var m = made
            m[keyPath: k] = "x"
            XCTAssertNotNil(wrong(m, info))
        }
    }

    func testExitCodes() {
        for (code, want) in [(10, Plan.Reason.noXcode), (11, .noXcodeGen), (12, .noSettings), (15, .signing), (16, .signing), (17, .noXcode)] {
            guard case .needsYou("why", _, let reason) = PhoneDelivery.archive(Int32(code), "why") else { return XCTFail("\(code)") }
            XCTAssertEqual(reason, want)
        }
        for code: Int32 in [18, 20, 22, 99] { guard case .failed = PhoneDelivery.archive(code, "why") else { return XCTFail("\(code)") } }
        for (code, want) in [(40, Plan.Reason.noKey), (41, .badKey), (43, .refused), (45, .agreement)] {
            guard case .stopped(.needsYou, _, _, let reason) = PhoneDelivery.upload(Int32(code), "why") else { return XCTFail("\(code)") }
            XCTAssertEqual(reason, want)
        }
        XCTAssertEqual(PhoneDelivery.upload(42, "why"), .taken)
        for code: Int32 in [44, -1] { XCTAssertEqual(PhoneDelivery.upload(code, "why"), .waiting("Cannot reach Apple", .noAnswer)) }
        for code: Int32 in [2, 22, 99] { guard case .failed = PhoneDelivery.upload(code, "why") else { return XCTFail("\(code)") } }
        let id = "57246542-96fe-1a63-e053-0824d011072a"
        XCTAssertEqual(PhoneDelivery.deliveryID("text\n{\"delivery_id\":\"\(id)\"}\n"), id)
        for bad in ["", "text", "{}", #"{"delivery_id":"../x"}"#] { XCTAssertNil(PhoneDelivery.deliveryID(bad)) }
    }

    func testSetup() {
        var env = ["AGENT_SIGN_TEAM_ID": "T", "AGENT_SIGN_BUNDLE_ID": "b"]
        PhoneDelivery.settings.forEach { env[$0] = "1" }
        func blocked(_ change: (inout Plan.PhoneSetup) -> Void = { _ in }) -> Plan.Reason? {
            var s = Plan.PhoneSetup(settings: env, testFlight: true, xcodeVersion: 26)
            change(&s)
            switch Plan.blocked(s) {
            case .needsYou(_, _, let r), .waiting(_, let r): return r
            default: return nil
            }
        }
        XCTAssertNil(blocked(), "it needs no AGENT_SIGN_DEVICE")
        XCTAssertEqual(blocked { $0.xcodeVersion = 25 }, .noXcode)
        XCTAssertEqual(blocked { $0.identity = false }, .signing)
        XCTAssertEqual(blocked { $0.key = false }, .noKey)
        XCTAssertEqual(blocked { $0.battery = 5 }, .battery)
        for k in PhoneDelivery.settings { XCTAssertEqual(blocked { $0.settings?[k] = nil }, .noSettings) }
    }

    // MARK: The plan

    func testSteps() {
        XCTAssertEqual(step(phone()), .archivePhone)
        Plan.began(.archivePhone, .archiving, in: &r, now: now)
        XCTAssertEqual(part.step?.number, 1)
        XCTAssertEqual(part.step?.of, 4)
        apply(.built(built), .archivePhone)
        XCTAssertEqual(part.number, "7.0")
        XCTAssertNil(step(phone()))
        XCTAssertEqual(part.state, .needsYou)
        XCTAssertEqual(part.reason, .ready)
        XCTAssertNil(step(phone(), after: 86400), "no prompt by itself")
        // Touch ID did not pass, or a request is open: the click is used up.
        for o in [Plan.Outcome.needsYou("Nothing was sent", next: "x", .ready), .waiting("Waits for an open request on vm")] {
            XCTAssertTrue(Plan.sendPhone(&r, d))
            XCTAssertEqual(step(phone()), .uploadPhone(built))
            apply(o, .uploadPhone(built))
            XCTAssertNil(part.upload)
            XCTAssertNil(step(phone(), after: 400))
            XCTAssertEqual(part.reason, .ready)
        }
        XCTAssertTrue(Plan.sendPhone(&r, d))
        step(phone())
        Plan.began(.uploadPhone(built), .sending, in: &r, now: now)
        XCTAssertEqual(part.upload?.sha256, "h", "saved before the upload")
        XCTAssertNil(part.upload?.sent)
        XCTAssertEqual(part.step?.number, 2)
        apply(.sent("id"), .uploadPhone(built))
        XCTAssertEqual(part.step?.number, 3)
        XCTAssertEqual(part.upload?.ends, now + 90 * 86400)
        guard case .askApple(let u) = step(phone()) else { return XCTFail("no question") }
        XCTAssertEqual(u.id, "id")
        XCTAssertNil(step(phone(), after: 30))
        apply(.waiting("Cannot reach Apple", .noAnswer), .askApple(u))
        XCTAssertEqual(part.reason, .noAnswer)
        guard case .askApple = step(phone(), after: 30) else { return XCTFail("no question") }
        apply(.inTestFlight(now + 1000), .askApple(u))
        XCTAssertEqual(part.upload?.ends, now + 1000, "Apple's date wins")
    }

    func testASettingThatCannotBeRead() {
        d = .init(readable: false)
        XCTAssertNil(step(phone()))
        XCTAssertEqual(part.reason, .badDelivery)
        XCTAssertTrue(part.next!.contains("phone-delivery.json"))
        XCTAssertTrue(Plan.retry("iphone", in: &r))
        XCTAssertNil(step(phone()))
        d = .init()
        XCTAssertEqual(step(phone()), .buildPhone)
    }

    /// The click counts for the next step only.
    func testTheClickIsNotKept() {
        func ready() {
            r = .init()
            d = .init(channel: .testflight, upload: .ask)
            step(phone())
            apply(.built(built), .archivePhone)
            step(phone())
            XCTAssertTrue(part.detail.contains("iOS picks the time"))
        }
        // No key: the click does nothing, also later.
        ready()
        d.upload = .off
        XCTAssertFalse(Plan.sendPhone(&r, d))
        r.parts[0].send = true
        XCTAssertNil(step(phone()))
        XCTAssertEqual(part.reason, .noKey)
        d.upload = .ask
        XCTAssertNil(step(phone()))
        // The other channel, the iPhone has it already, and a file that cannot be read.
        let ways: [() -> Void] = [{ self.d.channel = .xcode; self.step(self.phone(.current)) }, { self.step(self.phone(.current)) }, { self.d.readable = false; self.step(self.phone()) }]
        for way in ways {
            ready()
            XCTAssertTrue(Plan.sendPhone(&r, d))
            way()
            XCTAssertNil(part.send)
            d = .init(channel: .testflight, upload: .ask)
            XCTAssertNil(step(phone()))
        }
        XCTAssertFalse(Plan.sendPhone(&r, .init(upload: .ask)))
    }

    func testTheCommandSaysWhyItCannotSend() {
        func why(_ p: PhoneDelivery, key: Bool = true, _ b: Plan.Build?, runs: Bool = true) -> String? { p.cannotSend(key: key, build: b, runs: runs) }
        XCTAssertNil(why(d, built))
        XCTAssertTrue(why(d, built, runs: false)!.contains("does not run"))
        XCTAssertTrue(why(d, nil)!.contains("no built app"))
        XCTAssertTrue(why(d, .init(commit: new, path: "/x.app"))!.contains("no built app"))
        XCTAssertTrue(why(d, key: false, built)!.contains("no upload key"))
        XCTAssertTrue(why(.init(channel: .testflight), built)!.contains("no upload key"))
        XCTAssertTrue(why(.init(upload: .ask), built)!.contains("channel is xcode"))
        XCTAssertTrue(why(.init(readable: false), built)!.contains("cannot read"))
    }

    func testUploadsThatDoNotEndWell() {
        // Another build has the number.
        upload(.taken)
        XCTAssertEqual(part.state, .failed)
        XCTAssertEqual(step(phone(), after: 300), .archivePhone)
        XCTAssertEqual(part.number, "7.0", "the next one is above it")
        // Apple was away in the first try, and has the file after all.
        upload(.waiting("Cannot reach Apple", .noAnswer))
        XCTAssertEqual(part.build, built, "the same file goes again")
        XCTAssertNil(step(phone(), after: 299))
        XCTAssertEqual(part.reason, .noAnswer)
        XCTAssertNil(step(phone(), after: 1))
        XCTAssertEqual(part.reason, .ready, "each try needs the owner")
        XCTAssertTrue(Plan.sendPhone(&r, d))
        XCTAssertEqual(step(phone()), .uploadPhone(built))
        Plan.began(.uploadPhone(built), .sending, in: &r, now: now)
        apply(.taken, .uploadPhone(built))
        XCTAssertNotNil(part.upload?.sent)
        // These wait for the owner. Only a refused file is built again.
        for code: Int32 in [40, 41, 43, 45] {
            upload(PhoneDelivery.upload(code, "why"))
            XCTAssertEqual(part.state, .needsYou)
            XCTAssertNil(step(phone(), after: 86400))
            Plan.updateAll(&r)
            XCTAssertNil(step(phone()))
            XCTAssertTrue(Plan.retry("iphone", in: &r))
            XCTAssertEqual(step(phone()), code == 43 ? .archivePhone : nil)
        }
        // Apple's own check.
        upload(.sent(nil))
        guard case .askApple(let u) = step(phone()) else { return XCTFail("no question") }
        apply(.stopped(.needsYou, "Apple refused the version", next: "x", .refused), .askApple(u))
        XCTAssertNil(step(phone(), after: 86400))
        XCTAssertTrue(Plan.retry("iphone", in: &r))
        XCTAssertEqual(step(phone()), .archivePhone)
    }

    func testAutomaticUpload() {
        d = .init(channel: .testflight, upload: .auto, consent: 1)
        XCTAssertNil(step(phone(), may: false), "the consent does not start an update")
        XCTAssertEqual(part.reason, .behind)
        step(phone())
        apply(.built(built), .archivePhone)
        XCTAssertEqual(step(phone()), .uploadPhone(built))
        Plan.began(.uploadPhone(built), .sending, in: &r, now: now)
        apply(.waiting("Cannot reach Apple", .noAnswer), .uploadPhone(built))
        XCTAssertNil(step(phone(), after: 299))
        XCTAssertEqual(step(phone(), after: 1), .uploadPhone(built))
        apply(.waiting("Cannot reach Apple", .noAnswer), .uploadPhone(built))
        XCTAssertNil(step(phone(), after: 599))
        d.upload = .off
        XCTAssertNil(step(phone(), after: 1))
        XCTAssertEqual(part.reason, .noKey)
    }

    func testANewerReleaseDuringTheUpload() {
        step(phone())
        apply(.built(built), .archivePhone)
        XCTAssertTrue(Plan.sendPhone(&r, d))
        step(phone())
        Plan.began(.uploadPhone(built), .sending, in: &r, now: now)
        let next = Plan.Target(commit: String(repeating: "c", count: 40), release: "1.6.0")
        _ = Plan.step(&r, target: next, seen: [phone()], automatic: true, delivery: d, running: [Plan.phoneID], now: now)
        XCTAssertNil(part.upload)
        apply(.sent("id"), .uploadPhone(built))
        XCTAssertEqual(part.upload?.release, "1.5.0", "Apple has it")
        XCTAssertNil(part.since)
    }

    /// What the iPhone says about its app decides what counts.
    func testChannels() {
        XCTAssertNil(step(phone(.current)))
        XCTAssertEqual(part.state, .current)
        XCTAssertEqual(step(phone(.current, channel: "xcode")), .archivePhone, "the owner chose TestFlight")
        upload(.sent(nil))
        apply(.inTestFlight(nil), .askApple(part.upload!))
        XCTAssertNil(step(phone(uploaded: .current)))
        XCTAssertEqual(part.reason, .inTestFlight)
        XCTAssertNil(step(phone(channel: "appstore", uploaded: .current)))
        XCTAssertEqual(part.reason, .appStore)
        XCTAssertNil(step(phone(channel: "appstore", uploaded: .current), after: 85 * 86400), "the App Store version has no end")
        XCTAssertNil(step(phone(build: "7.0", uploaded: .current), after: -80 * 86400))
        XCTAssertEqual(part.state, .current, "the build counts, also when the commit is not known")
        // A copy from TestFlight that this desk did not send ends soon.
        r = .init()
        XCTAssertNil(step(phone(.current, days: 13), may: false))
        XCTAssertEqual(part.reason, .expires)
        XCTAssertNil(step(phone(.current, days: -1), may: false))
        XCTAssertEqual(part.reason, .ended)
        XCTAssertEqual(step(phone(.current, days: 13)), .archivePhone)
        // The way with Xcode does not take a build for TestFlight.
        apply(.built(built), .archivePhone)
        d.channel = .xcode
        XCTAssertEqual(step(phone()), .buildPhone)
    }

    func testSigningThatEnds() {
        var s = phone(.current)
        s.signingEnds = now + 31 * 86400
        step(s)
        XCTAssertNil(part.reason)
        step(s, after: 2 * 86400)
        XCTAssertEqual(part.state, .current)
        XCTAssertEqual(part.reason, .signing)
    }

    /// Reasons and steps for the screens.
    func testReasonsAndSteps() {
        func part(_ k: Plan.Kind, _ r: Plan.Reason?) -> String {
            let s = Plan.Part(id: "x", name: "x", kind: k, reason: r).step
            return s.map { "\($0.number)/\($0.of)" } ?? "-"
        }
        XCTAssertEqual([.checking, .building, .installing, .testing, .request, nil].map { part(.relay, $0) }, ["1/4", "2/4", "3/4", "4/4", "-", "-"])
        XCTAssertEqual([.unpacking, .building, .installing, .restarting].map { part(.desk, $0) }, ["1/3", "2/3", "3/3", "-"])
        XCTAssertEqual([.building, .installing, .checkingVersion].map { part(.phone, $0) }, ["1/3", "2/3", "3/3"])
        XCTAssertEqual([.archiving, .sending, .appleChecks, .inTestFlight].map { part(.phone, $0) }, ["1/4", "2/4", "3/4", "4/4"])
        // An iPhone that this Mac does not update does not count.
        d = .init()
        step(phone())
        apply(Plan.blocked(.init(settings: ["AGENT_SIGN_TEAM_ID": "T", "AGENT_SIGN_BUNDLE_ID": "b"]))!, .buildPhone)
        XCTAssertEqual(self.part.reason, .notChosen)
        r.parts.append(.init(id: "desk", name: "Agent Sign Desk", kind: .desk, state: .current))
        XCTAssertEqual(Plan.overall(r, automatic: true).title, "Everything that this Mac updates is up to date (1.5.0)")
        // A relay that went back, and one that did not install it.
        for (text, want) in [("the relay at \(new) did not stay up. Rolled back.", Plan.Reason.wentBack), ("no space", .failed)] {
            r = .init()
            for u in [RelayStatus.Update(mode: "on", state: "idle"), .init(mode: "on", state: "failed", target: new, error: text, checked: 1)] {
                _ = Plan.step(&r, target: t, seen: [.init(id: "rk", name: "vm", kind: .relay, standing: .behind, update: u)], automatic: true, running: [], now: now)
            }
            XCTAssertEqual(self.part.reason, want)
        }
    }

    /// A rollout.json from before the reasons and TestFlight.
    func testReadsAnOlderRollout() throws {
        let d = Data(#"{"owner":false,"parts":[{"id":"iphone","name":"iPhone","kind":"phone","version":"","state":"waiting","detail":"","failures":0,"stopped":false,"forced":false,"build":{"commit":"a","path":"/x.app"}}]}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(Plan.Rollout.self, from: d).parts[0].build?.path, "/x.app")
    }

    // MARK: Apple

    func testAppleConnectReadsOnlyThreePaths() async throws {
        let up = Plan.Upload(commit: new, release: "1.5.0", number: "7.0", sha256: "h", started: now, id: "57246542-96fe-1a63-e053-0824d011072a")
        for p in AppleConnect.paths(up, app: "123") + ["/v1/apps/123", "/v1/builds"] { XCTAssertTrue(AppleConnect.allowed(p), p) }
        for p in ["/v1/apps", "/v1/apps/123/builds", "/v1/buildUploads", "/v1/builds/1", "/v1/builds?a=b c", "/v1/builds\n", "/v1/users", "/v2/builds", "x/v1/builds",
                  "/v1/buildUploads/../apps", "/v1/builds?a=%2e", "@evil.example/v1/builds"] {
            XCTAssertFalse(AppleConnect.allowed(p), p)
        }
        var asked: [URLRequest] = []
        var answers: [(Int, String)] = [(200, "{}")]
        var a = AppleConnect()
        a.load = { r in
            asked.append(r)
            guard !answers.isEmpty else { throw URLError(.timedOut) }
            let (code, body) = answers.removeFirst()
            return (Data(body.utf8), HTTPURLResponse(url: r.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }
        _ = try await a.get(AppleConnect.paths(up, app: "123")[1], token: "T")
        XCTAssertEqual(asked[0].httpMethod, "GET")
        XCTAssertEqual(asked[0].url?.absoluteString, "https://api.appstoreconnect.apple.com/v1/builds?filter%5Bapp%5D=123&filter%5Bversion%5D=7.0&filter%5BpreReleaseVersion.version%5D=1.5.0")
        XCTAssertEqual(asked[0].value(forHTTPHeaderField: "Authorization"), "Bearer T")
        do {
            _ = try await a.get("/v1/users", token: "T")
            XCTFail("it asked")
        } catch {}
        XCTAssertEqual(asked.count, 1)

        let paths = AppleConnect.paths(up, app: "123"), away = Plan.Outcome.waiting("Cannot reach Apple", .noAnswer)
        for (given, want) in [([(404, ""), (200, #"{"data":[]}"#)], Plan.Outcome.processing), ([(404, ""), (404, "")], .processing), ([], away), ([(429, "")], away), ([(503, "")], away),
                              ([(401, "")], .cannotAsk), ([(403, "")], .cannotAsk), ([(200, "junk")], .processing)] {
            answers = given
            let got = await a.ask(paths, token: "T")
            XCTAssertEqual(got, want, "\(given)")
        }
    }

    func testReadsWhatAppleSays() {
        func read(_ s: String) -> Plan.Outcome { AppleConnect.read(Data(s.utf8)) }
        func upload(_ state: String, _ more: String = "") -> String { #"{"data":{"type":"buildUploads","id":"1","attributes":{"state":{"state":"\#(state)","errors":[]}}}\#(more)}"# }
        func build(_ state: String) -> String { #"{"type":"builds","id":"2","attributes":{"processingState":"\#(state)","expirationDate":"2027-01-15T08:00:00+00:00"}}"# }
        let ends = Date(timeIntervalSince1970: 1_800_000_000)
        for s in ["AWAITING_UPLOAD", "PROCESSING", "COMPLETE"] { XCTAssertEqual(read(upload(s)), .processing) }
        XCTAssertEqual(read(upload("COMPLETE", ",\"included\":[\(build("PROCESSING"))]")), .processing)
        XCTAssertEqual(read(upload("COMPLETE", ",\"included\":[\(build("VALID"))]")), .inTestFlight(ends))
        XCTAssertEqual(read("{\"data\":[\(build("VALID"))]}"), .inTestFlight(ends))
        XCTAssertEqual(read("{\"data\":[\(build("VALID").replacingOccurrences(of: ":00+", with: ":00.000+"))]}"), .inTestFlight(ends))
        for s in [upload("FAILED"), "{\"data\":[\(build("INVALID"))]}", "{\"data\":[\(build("FAILED"))]}"] {
            guard case .stopped(.needsYou, _, _, .refused) = read(s) else { return XCTFail(s) }
        }
        XCTAssertTrue("\(read(#"{"data":{"type":"buildUploads","attributes":{"state":{"state":"FAILED","errors":[{"code":"90","description":"No icon"}]}}}}"#))".contains("No icon"))
    }

    func testToken() throws {
        let key = P256.Signing.PrivateKey()
        let parts = try AppleConnect.token(key, id: "K", issuer: "I", paths: ["/v1/builds?filter[app]=1"], now: now).split(separator: ".").map(String.init)
        XCTAssertEqual(parts.count, 3)
        let sig = try P256.Signing.ECDSASignature(rawRepresentation: XCTUnwrap(Data(base64URL: parts[2])))
        XCTAssertTrue(key.publicKey.isValidSignature(sig, for: Data("\(parts[0]).\(parts[1])".utf8)))
        XCTAssertEqual(String(decoding: try XCTUnwrap(Data(base64URL: parts[0])), as: UTF8.self), #"{"alg":"ES256","kid":"K","typ":"JWT"}"#)
        XCTAssertEqual(String(decoding: try XCTUnwrap(Data(base64URL: parts[1])), as: UTF8.self),
                       #"{"aud":"appstoreconnect-v1","exp":1800001200,"iat":1800000000,"iss":"I","scope":["GET /v1/builds?filter[app]=1"]}"#)
    }

    /// The desk has no code that submits an app or asks for testers.
    func testTheSourcesHoldNoSubmission() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/agent-sign-desk").standardizedFileURL
        let files = try FileManager.default.contentsOfDirectory(atPath: sources.path).filter { $0.hasSuffix(".swift") }
        XCTAssertTrue(files.contains("AppleConnect.swift"))
        for f in files {
            let text = try String(contentsOf: sources.appendingPathComponent(f), encoding: .utf8)
            for word in ["reviewSubmissions", "appStoreVersions", "betaTesters", "httpMethod"] { XCTAssertFalse(text.contains(word), "\(f): \(word)") }
        }
    }

    // MARK: The key

    func testTheBox() throws {
        let mac = P256.KeyAgreement.PrivateKey(), other = P256.KeyAgreement.PrivateKey(), secret = Data("secret".utf8)
        let box = try UploadKey.seal(secret, to: mac.publicKey)
        func open(_ b: Data, _ k: P256.KeyAgreement.PrivateKey) throws -> Data { try UploadKey.open(b, to: k.publicKey) { try k.sharedSecretFromKeyAgreement(with: $0) } }
        XCTAssertEqual(try open(box, mac), secret)
        XCTAssertNotEqual(try UploadKey.seal(secret, to: mac.publicKey), box)
        XCTAssertThrowsError(try open(box, other))
        for i in [1, 70, box.count - 1] {
            var b = box
            b[i] ^= 1
            XCTAssertThrowsError(try open(b, mac))
        }
        XCTAssertThrowsError(try open(box.prefix(40), mac))
    }

    func testTheKeyFiles() throws {
        let k = UploadKey(dir: dir), pem = P256.Signing.PrivateKey().pemRepresentation, issuer = "57246542-96fe-1a63-e053-0824d011072a"
        XCTAssertFalse(k.exists)
        XCTAssertThrowsError(try k.add("not a key", id: "2X9R4HXF34", issuer: issuer))
        XCTAssertThrowsError(try k.add(P384.Signing.PrivateKey().pemRepresentation, id: "2X9R4HXF34", issuer: issuer))
        XCTAssertThrowsError(try k.add(pem, id: "../../x", issuer: issuer))
        XCTAssertThrowsError(try k.add(pem, id: "2X9R4HXF34", issuer: "me")) { XCTAssertFalse("\($0)".contains("me\"")) }
        XCTAssertFalse(k.exists)
        try skipIfScreenLocked()
        try PhoneDelivery(channel: .testflight, upload: .auto, consent: 5).save(dir)
        try k.add(pem, id: "2X9R4HXF34", issuer: issuer)
        XCTAssertTrue(k.exists)
        XCTAssertEqual(PhoneDelivery.load(dir), .init(channel: .testflight, upload: .ask, keyID: "2X9R4HXF34", issuer: issuer), "a new key asks")
        for n in ["upload-key.sealed", "upload-key.wrap"] {
            let url = dir.appendingPathComponent(n)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
            XCTAssertNil(try Data(contentsOf: url).range(of: Data("PRIVATE KEY".utf8)))
        }
        XCTAssertThrowsError(try k.open(nil), "no prompt by itself") { XCTAssertEqual(($0 as NSError).code, LAError.notInteractive.rawValue, "\($0)") }
        // The real prompt needs the owner: testTheOwnerOpensTheKey. This key opens without one.
        try k.save(pem, mode: .auto)
        XCTAssertEqual(try k.open("Send it"), pem)
        XCTAssertEqual(try k.open(nil), pem)
        try k.forget()
        XCTAssertFalse(k.exists)
        XCTAssertEqual(PhoneDelivery.load(dir), .init(channel: .testflight))
        XCTAssertThrowsError(try k.open("Send it"))
    }

    /// Software keys, and an owner who answers as the test says.
    private final class Box {
        var says: Error?, asked: [String] = [], breaks: PhoneDelivery.Upload?
        /// The mode of each key that was made.
        var modes: [PhoneDelivery.Upload] = []

        var enclave: UploadKey.Enclave {
            .init(make: { [self] mode in
                if breaks == mode { throw UpdateError("no key") }
                modes.append(mode)
                let k = P256.KeyAgreement.PrivateKey()
                return (Data([mode == .auto ? 1 : 0]) + k.rawRepresentation, k.publicKey)
            }, open: { [self] box, wrap, c in
                // A key of the mode `ask` opens only after the owner answered in this context.
                guard wrap.first == 1 || c === answered else { throw LAError(.notInteractive) }
                let k = try P256.KeyAgreement.PrivateKey(rawRepresentation: wrap.dropFirst())
                return try UploadKey.open(box, to: k.publicKey) { try k.sharedSecretFromKeyAgreement(with: $0) }
            }, ask: { [self] reason in
                asked.append(reason)
                if let says { throw says }
                let c = LAContext()
                answered = c
                return c
            })
        }
        private var answered: LAContext?
    }

    func testSendingWithoutAskingNeedsTheOwner() throws {
        let box = Box(), k = UploadKey(dir: dir, enclave: box.enclave), pem = P256.Signing.PrivateKey().pemRepresentation, issuer = "57246542-96fe-1a63-e053-0824d011072a"
        func files() -> [Data?] { ["upload-key.sealed", "upload-key.wrap", "phone-delivery.json"].map { try? Data(contentsOf: dir.appendingPathComponent($0)) } }
        try PhoneDelivery(channel: .testflight).save(dir)
        XCTAssertThrowsError(try k.sendAlone(now: now), "there is no key")
        try k.add(pem, id: "2X9R4HXF34", issuer: issuer)
        XCTAssertEqual(box.asked, [])
        let ask = files(), asks = PhoneDelivery.load(dir)
        XCTAssertEqual(asks.upload, .ask)

        // Nobody confirms it.
        box.says = LAError(.userCancel)
        XCTAssertThrowsError(try k.sendAlone(now: now))
        XCTAssertEqual(files(), ask)
        XCTAssertEqual(box.modes, [.ask], "nothing was made before the answer")
        box.says = nil
        // The new key cannot be made.
        box.breaks = .auto
        XCTAssertThrowsError(try k.sendAlone(now: now))
        XCTAssertEqual(files(), ask)
        box.breaks = nil
        // The setting cannot be saved after the key is sealed again: a folder has the place of the file.
        let url = PhoneDelivery.url(dir)
        XCTAssertThrowsError(try k.save(pem, mode: .auto) { throw UpdateError("the disk is full") })
        XCTAssertEqual(files(), ask, "the old key comes back")
        try Data("{".utf8).write(to: url)
        XCTAssertThrowsError(try k.sendAlone(now: now))
        XCTAssertEqual([files()[0], files()[1]], [ask[0], ask[1]])
        try asks.save(dir)

        // The owner confirms.
        try k.sendAlone(now: now)
        XCTAssertEqual(box.asked.last, "send new versions to TestFlight without asking")
        let alone = PhoneDelivery.load(dir)
        XCTAssertTrue(alone.auto)
        XCTAssertEqual(alone, .init(channel: .testflight, upload: .auto, keyID: "2X9R4HXF34", issuer: issuer, consent: 1_800_000_000))
        XCTAssertEqual(try k.open(nil), pem, "it opens without a person now")
        // A key that opens by itself is no reason to skip the owner.
        let before = box.asked.count
        try k.sendAlone(now: now)
        XCTAssertEqual(box.asked.count, before + 1)

        // Another text needs a new yes.
        var older = alone
        older.consentText = PhoneDelivery.consentText - 1
        XCTAssertFalse(older.auto)
        older.consentText = PhoneDelivery.consentText + 1
        XCTAssertFalse(older.auto)
        // The mode alone, from a file that somebody edits, is no consent.
        XCTAssertFalse(PhoneDelivery(channel: .testflight, upload: .auto).auto)

        // Off again, with no question.
        let questions = box.asked.count
        try k.askAgain()
        XCTAssertEqual(box.asked.count, questions)
        XCTAssertEqual(PhoneDelivery.load(dir), asks)
        XCTAssertThrowsError(try k.open(nil), "sealed for the owner again")
        // When the key cannot be sealed again, nothing goes out all the same.
        try k.sendAlone(now: now)
        box.breaks = .ask
        XCTAssertThrowsError(try k.askAgain())
        XCTAssertFalse(PhoneDelivery.load(dir).auto)
        box.breaks = nil

        // A new key asks.
        try k.sendAlone(now: now)
        try k.add(pem, id: "4K7Q2MX9RT", issuer: issuer)
        XCTAssertEqual(PhoneDelivery.load(dir), .init(channel: .testflight, upload: .ask, keyID: "4K7Q2MX9RT", issuer: issuer))
        XCTAssertThrowsError(try k.open(nil))
    }

    func testTheFormForAKey() {
        let pem = P256.Signing.PrivateKey().pemRepresentation, issuer = "57246542-96fe-1a63-e053-0824d011072a"
        XCTAssertNil(UploadKeyForm(pem: pem, keyID: "2X9R4HXF34", issuer: issuer).problem)
        XCTAssertEqual(UploadKeyForm(pem: "notes", keyID: "2X9R4HXF34", issuer: issuer).problem, .notAKey)
        for id in ["", "2x9r4hxf34", "2X9R4HXF3", "2X9R4HXF34\n", "../../../xx"] { XCTAssertEqual(UploadKeyForm(pem: pem, keyID: id, issuer: issuer).problem, .keyID, id) }
        XCTAssertEqual(UploadKeyForm(pem: pem, keyID: "2X9R4HXF34", issuer: "me").problem, .issuer)
        XCTAssertEqual(["AuthKey_2X9R4HXF34.p8", "notes.p8", "AuthKey_x.txt"].map(UploadKeyForm.keyID(inFile:)), ["2X9R4HXF34", "", ""])
        for p in [UploadKeyForm.Problem.notAKey, .keyID, .issuer, .noEnclave, .damaged, .notSaved] { XCTAssertFalse(p.text.contains(issuer) || p.text.contains("PRIVATE")) }
    }

    /// macOS writes: "Agent Sign Desk" is trying to <reason>.
    func testTheReasonOfTheSystemPrompt() {
        XCTAssertEqual(PhoneDelivery.sendReason("1.4.0", "1234.0"), "send Agent Sign 1.4.0 (1234.0) to TestFlight")
    }

    /// The text that the owner agrees to. Change `consentText` together with it.
    func testTheConsentIsForThisText() {
        XCTAssertEqual(PhoneDelivery.consentText, 2)
        XCTAssertEqual(Data(SHA256.hash(data: Data(SendAloneSheet.texts.joined(separator: "\n").utf8))).prefix(4).map { String(format: "%02x", $0) }.joined(), "cf422972")
    }

    /// The real Touch ID prompt. A test with no person at the Mac would wait for it without an end.
    func testTheOwnerOpensTheKey() throws {
        guard ProcessInfo.processInfo.environment["AGENT_SIGN_TEST_OWNER"] == "1" else { throw XCTSkip("AGENT_SIGN_TEST_OWNER is not 1: nobody is here for Touch ID") }
        let k = UploadKey(dir: dir), pem = P256.Signing.PrivateKey().pemRepresentation
        try k.save(pem, mode: .ask)
        XCTAssertEqual(try k.open("Send it"), pem)
    }
}
#endif
