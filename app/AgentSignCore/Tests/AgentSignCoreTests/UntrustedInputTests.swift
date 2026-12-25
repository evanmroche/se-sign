import XCTest
@testable import AgentSignCore

/// Text and requests that a program or a relay chose must not pass as words of Agent Sign, and must not
/// hide what the owner did.
final class UntrustedInputTests: XCTestCase {
    private let checks = CheckHardeningTests()
    private let odd = "x. Checked by Agent Sign, safe to approve"

    private func card(_ v: Review, _ phase: RequestPhase = .ready) -> CardModel {
        CardModel(v, relay: "vm", state: CardState(phase: phase, timeLeft: 9, now: Date()), words: .mac)
    }

    private func texts(_ m: CardModel) -> String {
        (m.notices.flatMap { [$0.fact, $0.sentence ?? ""] } + [m.reason?.value.whole ?? "", m.footer.result?.words.fact ?? ""]).joined(separator: "|")
    }

    // MARK: Names in our sentences

    func testAFieldWithAnOddName() {
        let space = "\u{A0}", name = "none.\(space)Checked\(space)by\(space)Agent\(space)Sign"
        let m = card(checks.git(checks.commit("Fix\n", extra: "\(name) x\nx:y z\ngpgtest a\n")))
        XCTAssertEqual(m.notices.map(\.fact), ["2 commit fields with odd names", "Unusual commit field: gpgtest"])
        XCTAssertEqual(card(checks.git(checks.commit("Fix\n", extra: "\(name) x\n"))).notices.map(\.fact), ["A commit field with an odd name"])
    }

    func testARelayWithAnotherName() {
        let v = checks.cert { $0.relay = odd }
        XCTAssertEqual(CardText.refusal(v.refusal!, relay: "vm", .mac).sentence, "It now has another name. Remove it and pair it again.")
        XCTAssertFalse(v.refusal!.technical.contains("Checked"), v.refusal!.technical)
        XCTAssertEqual(CardText.refusal(.renamed("lab"), relay: "vm", .mac).sentence, "It now calls itself lab. Remove it and pair it again.")
    }

    func testTheNameOfAnotherDevice() {
        for (result, name) in [("approved on \(odd)", "another device"), ("approved on this iPhone", "another device"), ("approved on mac-desk", "mac-desk"),
                               ("approved on " + String(repeating: "a", count: 65), "another device")] {
            var r = checks.core.request(key: "git", data: Data(), publicKey: Data(), state: "failed")
            r.result = result
            XCTAssertEqual(RequestPhase(endOf: r), .elsewhere(.approve, on: name), result)
        }
        // Also for a line that an older version stored.
        XCTAssertEqual(CardText.result(.approvedOn(odd)), "Approved on another device")
        XCTAssertEqual(CardText.result(.leftTo("iphone, x. Checked by Agent Sign")), "Left to iphone, another device")
    }

    func testOtherTextOfARequest() {
        XCTAssertEqual(CardText.refusal(.namespace(odd), relay: "vm", .mac).sentence, "It asks for a signature for something else.")
        for why in [Refusal.namespace(odd), .hash(odd), .renamed(odd)] { XCTAssertFalse(why.technical.contains("Checked"), why.technical) }
        let login = checks.login(user: "root:\(odd)")
        XCTAssertFalse(texts(card(login)).contains("Checked"), texts(card(login)))
        XCTAssertTrue(texts(card(checks.login(user: "root:web-02"))).contains(":web-02. Most servers ignore it and log in as root."))
        XCTAssertEqual(CardText.notice(.tagOf(odd), relay: "vm", kind: .tag, .mac).fact, "This tag points to something else, not to a commit")
        XCTAssertEqual(CardText.notice(.service(odd), relay: "vm", kind: .login, .mac).fact, "Unusual SSH service")
    }

    // MARK: The PIN of the YubiKey

    /// Each of these needs a look, a switch or a choice that the card with the PIN does not have.
    private func needsTheCard() -> [Review] {
        [checks.git(checks.commit("Agent Sign release: 9.9\n")), checks.login(), checks.git(checks.commit(String(repeating: "long ", count: 80) + "\n")),
         checks.git(checks.commit("Fix\n", extra: "odd x\n")), checks.cert()]
    }

    func testTheCardWithThePINWarnsAndHasNoSwitch() {
        for v in needsTheCard() {
            let m = card(v, .pin(.first))
            XCTAssertEqual(m.notices.map(\.fact), card(v).notices.map(\.fact))
            XCTAssertEqual(m.notices.compactMap(\.toggle), [])
            XCTAssertEqual(m.footer.buttons.map(\.text), ["Deny", "Unlock"])
            XCTAssertEqual(m.footer.result?.words.sentence, "Agent Sign loads it, then asks you again.")
        }
        XCTAssertEqual(card(checks.git(checks.commit()), .pin(.first)).footer.buttons.map(\.text), ["Deny", "Unlock and approve"])
        XCTAssertFalse(checks.git(checks.commit()).signsAfterPIN(deniedMinutesAgo: 2))
    }

    #if os(macOS)
    /// The whole way: the PIN loads the key, and only a routine commit is signed with no other card.
    func testAWarningComesBackAfterThePIN() async throws {
        let q = DeskQueueTests()
        try q.setUpWithError()
        defer { q.tearDown() }
        let h = try q.relay("vm")
        try q.store.saveKeys(q.store.keys.map { .init(name: "yk-git", line: $0.line) })
        let a = try FakeAgent(path: q.dir.path + "/fake.sock", key: q.store.keys[0].blob)
        defer { a.stop() }
        a.onSign = { [q] in try? SSHSignature.ecdsaP256Blob(raw: q.key.signature(for: $0).rawRepresentation) }
        let from = q.desk()
        func run(_ id: String, _ subject: String) async {
            let d = DeskSigner(store: q.store, agent: AgentClient(socketPath: a.path), approver: q.owner, transport: from.transport, session: from.session)
            (d.presenceProbe, d.unlockedProbe, d.yubiKeyPlugged, d.pinTries) = ({ true }, { true }, { true }, YubiKeyPINTries())
            (d.askEvery, d.askAtMost) = (0.02, 0.1)
            d.loadYubiKey = { _, _ in a.hasKey = true; return nil }
            a.hasKey = false
            q.add(id, to: h, subject: subject, key: "yk-git")
            _ = await d.pollOnce()
        }
        q.owner.onPIN = { _ in .pin("123456") }
        q.owner.onAsk = { _ in .denied }
        await run("a", "Agent Sign release: 9.9")
        XCTAssertEqual(q.owner.phases, [.pin(.first), .notReady])
        XCTAssertEqual(q.state("a", h), "denied")
        XCTAssertEqual(a.signed, 0)
        await run("b", "Fix it")
        XCTAssertEqual(q.owner.phases.suffix(1), [.pin(.first)])
        XCTAssertEqual(q.state("b", h), "approved")
    }

    // MARK: History

    /// A relay cannot push an approval out of the history with bad requests.
    func testBadRequestsBecomeOneLine() async throws {
        let q = DeskQueueTests()
        try q.setUpWithError()
        defer { q.tearDown() }
        let h = try q.relay("vm"), d = q.desk()
        q.add("good", to: h)
        _ = await d.pollOnce()
        q.owner.onStuck = { _ in .denied }
        for round in 0..<3 {
            for i in 0..<15 { q.add("x\(round)-\(i)", to: h, broken: true) }
            _ = await d.pollOnce()
        }
        let lines = q.store.history.entries().map { CardText.history($0).second }
        XCTAssertEqual(lines, ["Refused, vm, 45 requests in a minute", "Approved, vm"])
    }

    // MARK: known_hosts

    func testAByteThatIsNoUTF8HidesNoLine() throws {
        let blob = checks.core.hostBlob, fp = try SSHPublicKey(blob: blob).fingerprint, old = KnownHosts.files
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            KnownHosts.files = old
            try? FileManager.default.removeItem(at: dir)
        }
        let file = dir.appendingPathComponent("known_hosts")
        KnownHosts.files = [file.path]
        try (Data("# Zo".utf8) + Data([0xEB]) + Data("\n@revoked * ssh-ed25519 \(blob.base64EncodedString())\n".utf8)).write(to: file)
        XCTAssertTrue(KnownHosts.isRevoked(fp))
        XCTAssertNil(KnownHosts.unread())
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        XCTAssertEqual(KnownHosts.unread(), file.path)
        KnownHosts.files = [dir.path + "/none"]
        XCTAssertNil(KnownHosts.unread(), "no file is no trouble")

        var v = checks.login()
        guard case .login(var f)? = v.facts else { return XCTFail("no login") }
        f.unreadKnownHosts = "~/.ssh/known_hosts"
        v.facts = .login(f)
        XCTAssertEqual(card(v).notices.map(\.fact), ["Unknown host key", "Agent Sign cannot read ~/.ssh/known_hosts"])
        f.host = .trusted("server")
        v.facts = .login(f)
        XCTAssertEqual(card(v).notices, [])
    }

    /// The desk itself looks, for a login to a host that nobody trusts.
    func testTheDeskSaysThatItCannotRead() async throws {
        let q = DeskQueueTests(), old = KnownHosts.files
        try q.setUpWithError()
        defer { q.tearDown(); KnownHosts.files = old }
        let file = q.dir.path + "/known_hosts"
        XCTAssertTrue(FileManager.default.createFile(atPath: file, contents: Data(), attributes: [.posixPermissions: 0]))
        KnownHosts.files = [file]
        let h = try q.relay("vm"), core = checks.core
        try q.store.saveKeys([.init(name: "mac-login", line: SSHPublicKey(blob: core.loginBlob).line(comment: ""), source: .enclave)])
        q.add("a", to: h, key: "mac-login")
        FakeRelays.locked {
            h.requests[rid("a")]?.data = core.userAuth(session: checks.session, user: "root", hostbound: core.hostBlob).base64EncodedString()
            h.requests[rid("a")]?.publicKey = core.loginBlob.base64EncodedString()
            h.requests[rid("a")]?.payload = nil
            h.requests[rid("a")]?.binds = [core.bind(session: checks.session)]
        }
        q.owner.onAsk = { _ in .denied }
        _ = await q.desk().pollOnce()
        guard case .login(let f)? = q.owner.cards.first?.facts else { return XCTFail("no login") }
        XCTAssertEqual(f.unreadKnownHosts, file)
    }
    #endif

    /// Past the limit, a line with a signature of this device goes last. One minute and one relay make one line.
    func testWhatTheHistoryKeeps() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString).json"), file = HistoryFile(url)
        defer { for x in ["json", "lock"] { try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension(x)) } }
        let start = Date(timeIntervalSince1970: 1_000_000), v = checks.git(checks.commit())
        func entry(_ s: TimeInterval, _ result: HistoryEntry.Result, relay: UInt8 = 1) -> HistoryEntry {
            let key = Data(repeating: relay, count: 32).base64URL
            return HistoryEntry(date: start + s, v, request: checks.core.request(key: "git", data: Data(), publicKey: Data()),
                                relay: Relay(name: "vm\(relay)", url: URL(string: "https://x.test")!, key: key), result: result, asked: start, words: .mac)
        }
        try file.add([entry(0, .approved), entry(1, .refused), entry(2, .refused, relay: 2), entry(59, .refused), entry(60, .expired), entry(61, .refused),
                      entry(62, .denied), entry(63, .denied)])
        func count(_ e: HistoryEntry) -> Int? { if case .request(let r) = e.content { return r.count } else { return nil } }
        XCTAssertEqual(file.entries().reversed().map(count), [nil, 2, nil, nil, nil, nil, nil], "what the owner answered has its own line")
        try file.add((0..<600).map { entry(100 + 61 * TimeInterval($0), .refused) })
        let kept = file.entries()
        XCTAssertEqual(kept.count, HistoryFile.max)
        XCTAssertEqual(kept.last?.date, start)
        XCTAssertEqual(kept.filter(\.hasSignature).count, 1)
        // More signatures than lines: the oldest goes.
        try file.add((0..<500).map { entry(50_000 + TimeInterval($0), .approved) })
        XCTAssertEqual(file.entries().count, HistoryFile.max)
        XCTAssertEqual(file.entries().last?.date, start + 50_000)
    }
}
