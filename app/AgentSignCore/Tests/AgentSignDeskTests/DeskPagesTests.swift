#if os(macOS) && DEBUG
import AgentSignCore
import XCTest
@testable import AgentSignDeskUI
@testable import agent_sign_desk

/// What the pages of the relays, the keys and the trusted hosts say, and what their buttons do.
@MainActor
final class DeskPagesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_006_060) // 15 January 2027, 09:41 UTC
    private var time: ListTime { ListTime(now: now, locale: Locale(identifier: "en_GB"), timeZone: .gmt) }

    private func key(_ name: String, mac: Bool = false, protection: String = "Touch ID", dead: Bool = false) -> DeskSnapshot.KeyInfo {
        .init(name: name, fingerprint: "SHA256:x", publicKey: "line-\(name)", isEnclave: mac, protection: protection, dead: dead)
    }

    // MARK: Relays

    func testTheRowOfARelay() {
        func row(_ change: (inout DeskSnapshot.RelayInfo) -> Void) -> String {
            var r = DeskSnapshot.RelayInfo(name: "vm", url: "https://vm.test", rk: "rk", reachable: true)
            change(&r)
            let s = r.state(time)
            return "\(s.level) \(s.text)"
        }
        XCTAssertEqual(row { _ in }, "ok Connected")
        XCTAssertEqual(row { $0.viaLocal = true }, "ok Connected", "the open row says how")
        XCTAssertEqual(row { $0.reachable = nil }, "checking Checking")
        XCTAssertEqual(row { $0.keysStale = true }, "notice Has an old key list. Agent Sign sends it again.")
        XCTAssertEqual(row { $0.reachable = false }, "notice Cannot reach. Never answered")
        XCTAssertEqual(row { $0.reachable = false; $0.lastAnswer = now - 1740 }, "notice Cannot reach. Last answer 09:12")
        XCTAssertEqual(row { $0.reachable = false; $0.trouble = .wrongSigner }, "danger The answer is not from vm.")
        XCTAssertEqual(row { $0.reachable = false; $0.unpaired = true; $0.trouble = .unpaired }, "danger Does not know this Mac. Pair it again.")
    }

    func testTheFactsOfARelay() {
        var r = DeskSnapshot.RelayInfo(name: "vm", url: "https://vm.test", rk: "rk", reachable: false, problem: "raw", trouble: .behindProxy)
        XCTAssertEqual(r.reason?.text, "vm is not answering behind its proxy.")
        XCTAssertNil(r.reason?.raw, "our words say it")
        r.trouble = .other("raw")
        XCTAssertEqual(r.reason?.raw, "raw")
        r.trouble = .behindProxy
        XCTAssertEqual(r.keyList, "Up to date")
        r.keysStale = true
        XCTAssertEqual(r.keyList, "Not sent. Agent Sign tries again every 30 seconds.")
        r.heldKey = "mac-git"
        XCTAssertEqual(r.keyList, "Another device on vm has a key named mac-git. Delete or rename one of them. Agent Sign tries again every 5 minutes.")
        r.reachable = true
        XCTAssertNil(r.reason, "an old error")
        XCTAssertEqual([0, 2, 59, 60, 7300].map { DeskSnapshot.RelayInfo.ago(now - $0, now) }, ["1 s ago", "2 s ago", "59 s ago", "1 min ago", "2 h ago"])
    }

    func testWhatIsLeftAfterARemoval() {
        var relay = Relay(name: "vm", url: URL(string: "https://vm.test")!, key: "")
        relay.device = "Ann's Mac"
        func rest(_ t: RelayTrouble?, stays: Bool) -> Words? { removalRest(.init(relay: relay, problem: t.map { "\($0)" }, trouble: t, staysThere: stays)) }
        XCTAssertNil(rest(nil, stays: false))
        XCTAssertNil(rest(.unpaired, stays: false))
        XCTAssertEqual(rest(.removedNotSaved, stays: false)?.fact, "Removed vm")
        let away = rest(.notReached, stays: true)
        XCTAssertEqual(away?.sentence, "vm did not answer, so it still has this Mac on its list. Run this on vm:")
        XCTAssertEqual(away?.command, "sudo agent-sign unpair 'Ann'\\''s Mac'")
        XCTAssertEqual(rest(.clock, stays: true)?.sentence?.hasPrefix("vm did not remove this Mac"), true, "it did answer")
        relay.device = nil
        XCTAssertEqual(rest(.notReached, stays: true)?.command, "sudo agent-sign devices")
    }

    // MARK: Keys

    private func list(_ keys: [DeskSnapshot.KeyInfo], _ yk: DeskSnapshot.YubiKeyInfo = .init()) -> [String] {
        KeyList(DeskSnapshot(keys: keys, yubiKey: yk)).groups.flatMap { g in
            ["# \(g.title)"] + g.rows.map { r in "\(r.level) \(r.title)" + (r.second.map { " / \($0)" } ?? "") + (r.act.map { " [\($0.title)]" } ?? "") }
        }
    }

    func testTheMacKeys() {
        XCTAssertEqual(list([]), [])
        XCTAssertEqual(list([key("mac-git", mac: true, protection: "login password"), key("mac-login-work", mac: true), key("mac-git-x", mac: true, dead: true),
                             key("mac-login", mac: true, protection: "Touch ID or login password")]), [
            "# This Mac, Touch ID", "ok SSH login key, work / mac-login-work",
            "danger Git signing key, x / mac-git-x. Does not work: Touch ID was set up again. [Replace…]",
            "# This Mac, Touch ID or login password", "ok SSH login key / mac-login",
            "# This Mac, login password", "ok Git signing key / mac-git",
        ])
    }

    func testTheYubiKeyAndItsSlots() {
        let git = [key("yk-git")]
        XCTAssertEqual(list(git), ["# YubiKey, not plugged in", "off YubiKey git key / yk-git"])
        XCTAssertEqual(list(git, .init(count: 1)), [
            "# YubiKey, not loaded", "off YubiKey git key / yk-git", "off Load the YubiKey to see its other keys [Load…]",
        ])
        XCTAssertEqual(list(git, .init(count: 1, loaded: ["yk-git", "yk-ca"], hasYkman: true)), [
            "# YubiKey, plugged in", "ok YubiKey git key / yk-git", "off SSH login key / Not on this YubiKey yet [Make key…]",
            "off SSH access key / On the YubiKey. Agent Sign does not use it. [Add]",
        ])
        XCTAssertEqual(list(git, .init(count: 1, loaded: ["yk-login"], hasYkman: false)), [
            "# YubiKey, plugged in", "off YubiKey git key / yk-git. This YubiKey does not show it.", "off SSH login key / On the YubiKey. Agent Sign does not use it. [Add]",
            "off SSH access key / Not on this YubiKey yet", "off Making keys needs ykman",
        ])
        XCTAssertEqual(list([], .init(count: 2)), ["# YubiKey, not loaded", "notice Two YubiKeys are plugged in / Leave only one in to make or delete keys."])
    }

    func testOnlyAKeyOpens() {
        let l = KeyList(DeskSnapshot(keys: [key("mac-git", mac: true)], yubiKey: .init(count: 1, loaded: ["yk-git"])))
        XCTAssertEqual(l.openRows, ["key.mac-git"])
    }

    func testTheOwnerChoosesTheLoginPassword() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DeskStore(dir: dir), state = DeskState(store: store), actions = state.model.actions
        var asked: [Bool] = []
        state.makeEnclaveKey = { name, allowPassword in
            asked.append(allowPassword)
            return .init(name: name, line: "line-\(name)", source: .enclave, protection: allowPassword ? .password : .touchID)
        }
        state.macKeyTrouble = { .touchID("Open the lid.") }
        var end = await actions.createMacKey(.git, "work", false)
        XCTAssertEqual(end.next, .password)
        XCTAssertEqual(end.words.sentence, "Open the lid.")
        XCTAssertEqual(asked, [])
        XCTAssertNil(state.model.snapshot.keyMessage, "nothing was changed")
        end = await actions.createMacKey(.git, "work", true)
        XCTAssertEqual(asked, [true])
        XCTAssertEqual(end.publicKey, "line-mac-git-work")
        XCTAssertEqual(state.model.snapshot.keyMessage?.fact, "Made mac-git-work")
        XCTAssertNil(state.model.snapshot.keyWork)

        state.macKeyTrouble = { .noEnclave }
        end = await actions.createMacKey(.login, "", true)
        XCTAssertEqual(end.next, .nothing)
        XCTAssertEqual(asked, [true])

        end = await actions.perform(.deleteMac("mac-git-work"), "mac-git", "")
        XCTAssertFalse(end.isGood, "another name was typed")
        XCTAssertEqual(store.keys.count, 1)
        end = await actions.perform(.deleteMac("mac-git-work"), "mac-git-work", "")
        XCTAssertEqual(end, KeyEnd(Words(.ok, "Deleted mac-git-work")))
        XCTAssertEqual(store.keys, [])
    }

    func testAYubiKeyWithAKeyThatNobodySees() {
        XCTAssertEqual(list([key("yk-git")], .init(count: 1, loaded: ["yk-git"], hasYkman: true, used: ["yk-git", "yk-ca"])), [
            "# YubiKey, plugged in", "ok YubiKey git key / yk-git", "off SSH login key / Not on this YubiKey yet [Make key…]",
            "off SSH access key / Load the YubiKey to see the key that it has. [Load…]",
        ])
        // With no key at all, a PIN loads nothing.
        XCTAssertEqual(list([], .init(count: 1, hasYkman: true, used: [])).filter { $0.contains("Load") }, [])
        XCTAssertEqual(list([], .init(count: 1, hasYkman: true, used: [])).filter { $0.contains("[Make key…]") }.count, 3)
        XCTAssertEqual(list([key("yk-git")], .init(count: 2)).dropFirst().first, "notice Two YubiKeys are plugged in / Leave only one in to make or delete keys.", "over the keys")
    }

    func testAFailedDeleteKeepsThePermission() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let key = DeskSettings.allowYubiKeyDeleteKey, old = UserDefaults.standard.object(forKey: key)
        defer {
            UserDefaults.standard.set(old, forKey: key)
            try? FileManager.default.removeItem(at: dir)
        }
        UserDefaults.standard.set(true, forKey: key)
        let state = DeskState(store: DeskStore(dir: dir))
        let end = await state.model.actions.perform(.deleteFromYubiKey("yk-git", serial: "1", fingerprint: "SHA256:x"), "yk-git", "123456")
        XCTAssertFalse(end.isGood)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: key), "nothing was deleted, so the owner can try again")
    }

    // MARK: Trusted hosts

    func testTheHosts() {
        func host(_ fp: String, _ name: String, _ days: Double?, relay: String? = nil) -> DeskSnapshot.HostInfo {
            .init(fingerprint: fp, name: name, trusted: days.map { now - $0 * 86_400 }, relay: relay)
        }
        var s = DeskSnapshot(hosts: [host("b", "web", 1), host("a", "web", nil), host("c", "Db", 0, relay: "vm"), host("d", "backup", 12)])
        let all = DeskHost.all(s)
        XCTAssertEqual(all.map(\.name), ["backup", "Db", "web"])
        XCTAssertEqual(all.map(\.second), [nil, nil, "2 keys"])
        XCTAssertEqual(all[1].keys.map { DeskHost.trusted($0, time) }, ["Trusted today, on a request from vm"])
        XCTAssertEqual(all[2].keys.map { DeskHost.trusted($0, time) }, ["Trusted before this version", "Trusted yesterday"])

        // A login that showed another key for the name.
        func login(_ named: String, _ fp: String) -> HistoryEntry {
            var e = HistoryEntry.sample(1, "x", .denied, claims: [ClaimRow("Host", Claim(named)!)])
            if case .request(var r) = e.content { r.unknownHostKey = fp; e.content = .request(r) }
            return e
        }
        s.history = [login("other", "z"), login("WEB.", "n"), login("web", "older"), login("db", "c")]
        let other = DeskHost.all(s).map(\.other)
        XCTAssertEqual(other.map { $0?.fingerprint }, [nil, nil, "n"], "a key that is trusted now is no news")
        XCTAssertEqual(other[2]?.firstName, "", "the relay said the name, so the owner types it")
    }

    // MARK: Pairing with a real relay

    /// The function that the sheet calls, against the relay of this repo. AGENT_SIGN_PAIR_LINK is a link
    /// of `agent-sign pair`, and the desk has the software keys of a test.
    func testPairWithARealRelay() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let text = env["AGENT_SIGN_PAIR_LINK"], env["AGENT_SIGN_DESK_SOFTWARE_TRANSPORT"] == "1", let home = env["AGENT_SIGN_DESK_HOME"] else {
            throw XCTSkip("AGENT_SIGN_PAIR_LINK is not set")
        }
        let store = DeskStore(dir: URL(fileURLWithPath: home)), state = DeskState(store: store), actions = state.model.actions
        let link = try PairingLink(text)
        guard case .failure(let none) = await actions.pair(link, "test-mac") else { return XCTFail("paired with no key") }
        XCTAssertEqual(none.trouble, .noKeys)
        // The code is still good. A key of software: this Mac may have no Secure Enclave.
        state.macKeyTrouble = { nil }
        let line = try XCTUnwrap(env["AGENT_SIGN_TEST_KEY"])
        state.makeEnclaveKey = { name, _ in .init(name: name, line: line, source: .enclave, protection: .touchID) }
        let made = await actions.createMacKey(.git, "", false)
        XCTAssertTrue(made.isGood, "\(made)")
        switch await actions.pair(link, "test-mac") {
        case .success(let p):
            XCTAssertEqual(p.keys.map(\.name), ["mac-git"])
            XCTAssertEqual(p.relay.device, "test-mac")
        case .failure(let e): return XCTFail("\(e)")
        }
        guard case .failure(let used) = await actions.pair(link, "test-mac") else { return XCTFail("a link works once") }
        XCTAssertEqual(used.trouble, .oldLink)
        let rk = try XCTUnwrap(state.model.snapshot.relays.first?.rk)
        let sent = await actions.sendKeys(rk)
        XCTAssertNil(sent)
        guard case .success(let gone) = await actions.removeRelay(rk) else { return XCTFail("not removed") }
        XCTAssertFalse(gone.staysThere, gone.problem ?? "")
        XCTAssertEqual(state.model.snapshot.relays, [])
    }
}
#endif
