import Foundation
import XCTest
@testable import AgentSignCore
#if os(macOS)
import CryptoKit

/// The desk's parts around the cards: the PIN count, ssh-add, known_hosts, key protection,
/// presence, and the relay list.
final class DeskSafetyTests: XCTestCase {
    var dir = URL(fileURLWithPath: "/tmp")
    var store: DeskStore!
    let sshAdd = YubiKeyLoader.sshAdd, removeTimeout = YubiKeyLoader.removeTimeout, loadTimeout = YubiKeyLoader.loadTimeout
    let knownHosts = KnownHosts.files, console = DeskPresence.consolePath

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: "/tmp/sdsafe-\(UUID().uuidString.prefix(6))")
        store = DeskStore(dir: dir)
        FakeRelays.locked { FakeRelays.hosts = [:] }
    }

    override func tearDown() {
        YubiKeyLoader.sshAdd = sshAdd
        YubiKeyLoader.removeTimeout = removeTimeout
        YubiKeyLoader.loadTimeout = loadTimeout
        KnownHosts.files = knownHosts
        DeskPresence.consolePath = console
        unsetenv("AGENT_SIGN_PKCS11")
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: PIN tries

    func testPINTriesStopAtTheLimitAndAfterTwoAtOnce() {
        let t = YubiKeyPINTries()
        XCTAssertNotNil(t.attempt { "agent refused operation" })
        // One failed and one runs: a third could lock the YubiKey.
        let err = t.attempt {
            XCTAssertFalse(t.mayTry)
            XCTAssertFalse(YubiKeyLoader.usedPIN(t.attempt { XCTFail("ran"); return nil } ?? ""))
            return "agent refused operation"
        }
        XCTAssertNotNil(err)
        XCTAssertEqual(t.failed, 2)
        XCTAssertNotNil(t.attempt { XCTFail("used a third PIN"); return nil })
    }

    func testPINTriesStartAgainAfterASuccessOrALoadByHand() {
        let t = YubiKeyPINTries()
        _ = t.attempt { "no" }
        XCTAssertNil(t.attempt { nil })
        XCTAssertEqual(t.failed, 0)
        let old = t.stamp
        _ = t.attempt { "no" }
        // A listing from before the failure, and a key that never left the agent, prove nothing.
        t.saw(yubiKeyInAgent: false, stamp: old)
        t.saw(yubiKeyInAgent: true, stamp: t.stamp)
        XCTAssertEqual(t.failed, 1)
        t.saw(yubiKeyInAgent: false, stamp: t.stamp)
        XCTAssertEqual(t.failed, 1)
        t.saw(yubiKeyInAgent: true, stamp: t.stamp)
        XCTAssertEqual(t.failed, 0)
    }

    /// The window's key actions share the count.
    func testTheWindowStopsAtTheLimitToo() async throws {
        let m = DeskKeyManager(store: store, agentSocket: "", transport: { throw KeyError("none") })
        m.pinTries = YubiKeyPINTries()
        m.yubiKeySerial = { "123" }
        nonisolated(unsafe) var loads = 0
        m.loadYubiKey = { _, _ in loads += 1; return "agent refused operation" }
        for _ in 0..<4 {
            do { _ = try await m.createOnYubiKey("yk-git", pin: "123456"); XCTFail("made a key") } catch {}
        }
        XCTAssertEqual(loads, 2)
    }

    // MARK: ssh-add

    /// Makes `script` the ssh-add that the loader runs.
    func fakeSSHAdd(_ script: String) throws {
        let path = dir.appendingPathComponent("ssh-add").path
        try ("#!/bin/sh\n" + script).write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
        YubiKeyLoader.sshAdd = path
        setenv("AGENT_SIGN_PKCS11", path, 1)
    }

    /// A stuck ssh-add, and a child of it that holds its output open, end with the timeout.
    func testAStuckSSHAddTimesOut() throws {
        try fakeSSHAdd("[ \"$1\" = -e ] && exit 1\nsleep 30 &\necho $! > \(dir.path)/child\nwait\n")
        YubiKeyLoader.loadTimeout = 1
        let start = Date()
        let err = try XCTUnwrap(YubiKeyLoader.load(pin: "123456", agentSocket: "/none"))
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertTrue(err.contains("timed out"), err)
        XCTAssertTrue(YubiKeyLoader.usedPIN(err), "the PIN may have been used")
        let child = try XCTUnwrap(pid_t(String(contentsOfFile: dir.path + "/child", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        var alive = true
        for _ in 0..<100 where alive {
            alive = kill(child, 0) == 0
            if alive { usleep(20_000) }
        }
        XCTAssertFalse(alive, "a child of ssh-add still runs")
    }

    /// An agent that does not even drop the library gets no PIN.
    func testAStuckAgentGetsNoPIN() throws {
        try fakeSSHAdd("echo \"$1\" >> \(dir.path)/log\nexec sleep 30\n")
        YubiKeyLoader.removeTimeout = 1
        let err = try XCTUnwrap(YubiKeyLoader.load(pin: "123456", agentSocket: "/none"))
        XCTAssertFalse(YubiKeyLoader.usedPIN(err), err)
        XCTAssertEqual(try String(contentsOfFile: dir.path + "/log", encoding: .utf8), "-e\n")
    }

    /// ssh-add that ends before it reads the PIN must not end the desk (SIGPIPE).
    func testSSHAddThatExitsAtOnce() throws {
        try fakeSSHAdd("exit 1\n")
        for _ in 0..<100 { XCTAssertNotNil(YubiKeyLoader.load(pin: "123456", agentSocket: "/none")) }
    }

    func testTextThatIsNoPINIsNotSent() throws {
        try fakeSSHAdd("echo \"$1\" >> \(dir.path)/log\n")
        for bad in ["", "12345", "123456789", "git push"].dropLast() {
            XCTAssertFalse(YubiKeyLoader.usedPIN(try XCTUnwrap(YubiKeyLoader.load(pin: bad, agentSocket: "/none"))), bad)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path + "/log"))
    }

    // MARK: known_hosts

    func testARevokedHostKeyIsNamedByNoLine() throws {
        let line = try SSHPublicKey(blob: SSHSignature.p256PublicKeyBlob(x963: P256.Signing.PrivateKey().publicKey.x963Representation))
            .line(comment: "")
        let fp = try SSHPublicKey(line: line).fingerprint
        let a = dir.appendingPathComponent("a").path, b = dir.appendingPathComponent("b").path
        KnownHosts.files = [a, b]
        try "server \(line)\n".write(toFile: a, atomically: true, encoding: .utf8)
        try "".write(toFile: b, atomically: true, encoding: .utf8)
        XCTAssertFalse(KnownHosts.isRevoked(fp))
        XCTAssertEqual(KnownHosts.names(for: fp), ["server"])
        for hosts in ["server", "*", "|1|x=|y="] {
            try "@revoked\t\(hosts) \(line)\n".write(toFile: b, atomically: true, encoding: .utf8)
            XCTAssertTrue(KnownHosts.isRevoked(fp), hosts)
            XCTAssertEqual(KnownHosts.names(for: fp), [], hosts)
        }
    }

    /// A login to a revoked host key is refused: the card has only Deny. Also for a host
    /// that the owner trusted before, and for a host certificate around that key.
    func testARevokedHostKeyIsRefused() async throws {
        let q = DeskQueueTests()
        try q.setUpWithError()
        defer { q.tearDown() }
        let mine = SSHSignature.p256PublicKeyBlob(x963: q.key.publicKey.x963Representation)
        let host = P256.Signing.PrivateKey()
        let hostBlob = SSHSignature.p256PublicKeyBlob(x963: host.publicKey.x963Representation)
        let hostKey = try SSHPublicKey(blob: hostBlob)
        try q.store.saveKeys([.init(name: "mac-login", line: try SSHPublicKey(blob: mine).line(comment: ""), source: .enclave)])
        let a = try q.relay("a")
        let session = Data(repeating: 7, count: 32)
        var w = SSHWriter()
        w.string(session); w.byte(50); w.string("root"); w.string("ssh-connection"); w.string("publickey")
        w.byte(1); w.string("ecdsa-sha2-nistp256"); w.string(mine)
        let hostSig = SSHSignature.ecdsaP256Blob(raw: try host.signature(for: session).rawRepresentation)
        // A certificate for the same key, as the host can send it.
        try (hostKey.line(comment: "h") + "\n").write(toFile: dir.path + "/h.pub", atomically: true, encoding: .utf8)
        let made = ToolRunner.run("/bin/sh", ["-ec", "ssh-keygen -q -t ed25519 -N '' -f ca; ssh-keygen -q -s ca -I host -h -n server h.pub"],
                                  env: ["PATH": "/usr/bin:/bin"], cwd: dir.path, timeout: 30)
        XCTAssertEqual(made.code, 0, String(decoding: made.output, as: UTF8.self))
        let cert = try String(contentsOfFile: dir.path + "/h-cert.pub", encoding: .utf8).split(separator: " ")[1]
        func add(_ id: String, hostKey: String = hostBlob.base64EncodedString()) {
            q.add(id, to: a, key: "mac-login")
            FakeRelays.locked {
                a.requests[rid(id)]?.data = w.data.base64EncodedString()
                a.requests[rid(id)]?.binds = [.init(hostKey: hostKey, sessionID: session.base64EncodedString(),
                                               signature: hostSig.base64EncodedString(), forwarding: false)]
            }
        }
        let file = dir.appendingPathComponent("known_hosts").path
        KnownHosts.files = [file]
        try "server \(hostKey.line(comment: ""))\n".write(toFile: file, atomically: true, encoding: .utf8)
        q.owner.onAsk = { _ in .denied }
        q.owner.onStuck = { _ in .denied }
        let d = q.desk()
        add("plain")
        _ = await d.pollOnce()
        XCTAssertTrue(q.owner.cards.last?.rows.contains { $0.label == "ssh knows" && $0.value == "server" } == true)
        XCTAssertEqual(q.owner.trustOffered, [true])
        try "server \(hostKey.line(comment: ""))\n@revoked * \(hostKey.line(comment: ""))\n".write(toFile: file, atomically: true, encoding: .utf8)
        var lines: [String] = []
        add("revoked")
        lines += await d.pollOnce()
        try q.store.savePins([hostKey.fingerprint: "server"])
        add("pinned")
        lines += await d.pollOnce()
        add("certified", hostKey: String(cert))
        lines += await d.pollOnce()
        XCTAssertEqual(q.owner.phases, [.notReady, .refused], "one card a minute for refused requests")
        XCTAssertEqual(q.owner.asked[1].review.refusal, .revoked(file: file))
        XCTAssertEqual(q.owner.trustOffered, [true, false])
        XCTAssertEqual(lines.filter { $0.contains("refused (\(file) marks the host key as revoked)") }.count, 3, "\(lines)")
        for id in ["revoked", "pinned", "certified"] {
            XCTAssertEqual(FakeRelays.locked { a.requests[rid(id)]?.state }, "denied", id)
        }

        // Revoked while the card is up: Approve makes no signature.
        try "".write(toFile: file, atomically: true, encoding: .utf8)
        q.owner.onAsk = { _ in
            try? "@revoked * \(hostKey.line(comment: ""))\n".write(toFile: file, atomically: true, encoding: .utf8)
            return .approved
        }
        d.enclaveSign = { _, _, _, _ in throw KeyError("no touch") }
        add("during")
        lines = await d.pollOnce()
        XCTAssertEqual(q.owner.phases.suffix(2), [.notReady, .refused])
        XCTAssertFalse(q.owner.shown.contains(.waitingForOwner(.biometry)))
        XCTAssertEqual(lines.filter { $0.contains("marks the host key as revoked") }.count, 1, "\(lines)")
        XCTAssertEqual(FakeRelays.locked { a.requests[rid("during")]?.state }, "denied")
    }

    // MARK: Keys and relays

    func testKeysFileFromBeforeStillLoads() throws {
        let old = #"[{"line":"ecdsa-sha2-nistp256 AAAA x","name":"mac-git","source":"enclave"}]"#
        try old.write(to: dir.appendingPathComponent("keys.json"), atomically: true, encoding: .utf8)
        let k = try XCTUnwrap(try store.keysForWrite().first)
        XCTAssertNil(k.protection)
        XCTAssertEqual(k.protectionText, "Touch ID or login password")
        try store.saveKeys([.init(name: "mac-git", line: "x", source: .enclave, protection: .password)])
        XCTAssertEqual(store.keys.first?.protection, .password)
    }

    func manager() -> DeskKeyManager {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [FakeRelays.self]
        let t = SoftwareTransport(key: P256.Signing.PrivateKey())
        return DeskKeyManager(store: store, agentSocket: "", transport: { t }, session: URLSession(configuration: c))
    }

    func pairedRelay() throws -> FakeRelays.Host {
        let h = FakeRelays.Host()
        FakeRelays.locked { FakeRelays.hosts["r.test"] = h }
        try store.saveRelays([Relay(name: "r", url: URL(string: "https://r.test")!, key: h.key.publicKey.rawRepresentation.base64URL)])
        return h
    }

    /// Another device holds one name: the other keys still reach the relay, so a deleted key
    /// leaves it. The owner reads why, and the relay stays stale.
    func testANameThatAnotherDeviceHoldsDoesNotBlockTheOthers() async throws {
        let h = try pairedRelay()
        FakeRelays.locked { h.script = { c in
            c.path == "/v1/keys" && String(decoding: c.body, as: UTF8.self).contains("mac-git")
                ? .json(409, Data(#"{"error":"key name mac-git is held by another device"}"#.utf8)) : nil
        } }
        try store.saveKeys([.init(name: "mac-git", line: "a", source: .enclave), .init(name: "yk-git", line: "b"), .init(name: "yk-login", line: "c")])
        let out = try await manager().removeYubiKeyKey("yk-login", confirm: "yk-login")
        XCTAssertTrue(out.text.contains("mac-git is held by another device"), out.text)
        XCTAssertEqual(out.sync.partly, ["r"])
        XCTAssertEqual(store.data.relays.values.map(\.heldKey), [out.sync.held["r"]])
        XCTAssertNotNil(out.sync.held["r"])
        let last = try XCTUnwrap(FakeRelays.locked { h.calls.last })
        let sent = try JSONDecoder().decode([String: [String: String]].self, from: last.body)
        XCTAssertEqual(sent, ["keys": ["yk-git": "b"]])
        XCTAssertEqual(store.relays.first?.keysStale, true)
        XCTAssertEqual(store.keys.map(\.name), ["mac-git", "yk-git"])
    }

    /// forget asks the relay to remove this device, and forgets the relay whatever it answers.
    func testForgetTellsTheRelay() async throws {
        for (reply, removed) in [(FakeRelays.Reply.json(200, Data(#"{"ok":true}"#.utf8)), true),
                                 (.json(404, Data(#"{"error":"not found"}"#.utf8)), false), (.lost(0), false)] {
            let h = try pairedRelay()
            FakeRelays.locked { h.script = { _ in reply } }
            try Data("studio".utf8).write(to: dir.appendingPathComponent("device"))
            let text = try await manager().forget(store.relays[0])
            XCTAssertEqual(FakeRelays.locked { h.calls.first.map { "\($0.method) \($0.path)" } }, "DELETE /v1/device")
            XCTAssertEqual(store.relays, [])
            // The name comes from the last pairing with any relay, so the text sends the owner to
            // the relay's own list.
            XCTAssertEqual(text.contains("sudo agent-sign devices"), !removed, text)
            XCTAssertEqual(text.contains("studio"), !removed, text)
            XCTAssertFalse(text.contains("unpair studio"), text)
        }
    }

    /// A relay paired by this version has the device name in its record, so the text has the
    /// whole command.
    func testForgetPrintsTheUnpairCommand() async throws {
        let h = try pairedRelay()
        FakeRelays.locked { h.script = { _ in .lost(0) } }
        try store.updateRelays { $0.map { var r = $0; r.device = "Ada's Mac"; return r } }
        let text = try await manager().forget(store.relays[0])
        XCTAssertTrue(text.hasSuffix(#"run: sudo agent-sign unpair 'Ada'\''s Mac'"#), text)
    }

    // MARK: The log

    func testALargeLogIsCutInPlace() throws {
        let path = dir.appendingPathComponent("desk.log").path, line = String(repeating: "x", count: 99) + "\n"
        func size() throws -> Int { try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.size] as? Int) }
        for append in [O_APPEND, 0] {
            try (String(repeating: line, count: DeskLog.max / 100 + 1) + "last\n").write(toFile: path, atomically: false, encoding: .utf8)
            let full = try size()
            let fd = open(path, O_WRONLY | append)
            defer { close(fd) }
            lseek(fd, 0, SEEK_END)
            // This desk writes to another place, such as a terminal.
            DeskLog.trim(path, outputs: [])
            XCTAssertEqual(try size(), full)
            DeskLog.trim(path, outputs: [fd])
            XCTAssertEqual(write(fd, "next\n", 5), 5)
            let text = try String(contentsOfFile: path, encoding: .utf8)
            XCTAssertLessThan(text.utf8.count, DeskLog.keep + 10)
            XCTAssertTrue(text.hasPrefix(line))
            XCTAssertTrue(text.hasSuffix(line + "last\nnext\n"))
            // A small log stays as it is.
            let small = try size()
            DeskLog.trim(path, outputs: [fd])
            XCTAssertEqual(try size(), small)
        }
    }

    // MARK: Presence

    /// Another user's session is on the screen: this one is not at the desk, although the Mac is
    /// unlocked and in use.
    func testABackgroundSessionIsNotAtTheDesk() throws {
        let mine = dir.appendingPathComponent("console").path
        XCTAssertTrue(FileManager.default.createFile(atPath: mine, contents: nil))
        DeskPresence.consolePath = mine
        XCTAssertTrue(DeskPresence.onConsole())
        DeskPresence.consolePath = "/none"
        XCTAssertFalse(DeskPresence.onConsole())
        XCTAssertFalse(DeskPresence.unlocked())
        XCTAssertFalse(DeskPresence.atDesk())
        if getuid() != 0 {
            DeskPresence.consolePath = "/etc/hosts" // Owned by root.
            XCTAssertFalse(DeskPresence.onConsole())
        }
    }
}
#endif

/// The desk's rules that need no Mac.
final class DeskRelayRulesTests: XCTestCase {
    func relay(_ name: String, _ byte: UInt8) -> Relay {
        Relay(name: name, url: URL(string: "https://x.test")!, key: Data(repeating: byte, count: 32).base64URL)
    }

    /// The name is the certificate principal: another relay with a paired name is refused, and
    /// the same relay can pair again.
    func testPairingRefusesATakenName() {
        let a = relay("build-vm", 1), b = relay("build-vm", 2)
        XCTAssertNil(DeskKeyRules.pairingRefusal(name: a.name, rk: a.rk, paired: []))
        XCTAssertNil(DeskKeyRules.pairingRefusal(name: a.name, rk: a.rk, paired: [a]))
        XCTAssertNil(DeskKeyRules.pairingRefusal(name: "other", rk: b.rk, paired: [a]))
        XCTAssertTrue(DeskKeyRules.pairingRefusal(name: b.name, rk: b.rk, paired: [a])?.description.contains(a.rk) == true)
    }

    func testFindsARelayByNameOrRK() throws {
        let a = relay("vm", 1), b = relay("vm", 2), c = relay("other", 3)
        XCTAssertEqual(try DeskKeyRules.relay("other", in: [a, b, c]), c)
        XCTAssertEqual(try DeskKeyRules.relay(b.rk, in: [a, b, c]), b)
        XCTAssertThrowsError(try DeskKeyRules.relay("vm", in: [a, b, c])) { XCTAssertTrue("\($0)".contains(b.rk), "\($0)") }
        XCTAssertThrowsError(try DeskKeyRules.relay("none", in: [a]))
    }

    func testHeldKeyName() {
        XCTAssertEqual(DeskKeyRules.heldKeyName(in: "key name mac-git is held by another device"), "mac-git")
        XCTAssertEqual(DeskKeyRules.heldKeyName(in: "key mac-git is held by another device"), "mac-git")
        XCTAssertNil(DeskKeyRules.heldKeyName(in: "the relay holds 4 devices already"))
    }

    /// A key that the login password can use is made only when the owner asks for it.
    func testMacKeyProtection() throws {
        XCTAssertEqual(try DeskKeyRules.macKeyProtection(touchIDUsable: true, errorCode: nil, allowPassword: true), .touchID)
        for code in [-6, -7, -8, nil] as [Int?] {
            XCTAssertThrowsError(try DeskKeyRules.macKeyProtection(touchIDUsable: false, errorCode: code, allowPassword: false)) {
                XCTAssertTrue("\($0)".contains("--allow-password"), "\($0)")
            }
            XCTAssertEqual(try DeskKeyRules.macKeyProtection(touchIDUsable: false, errorCode: code, allowPassword: true), .password)
        }
    }
}
