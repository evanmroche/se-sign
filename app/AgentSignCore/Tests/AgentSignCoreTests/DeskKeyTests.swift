import Foundation
import XCTest
@testable import AgentSignCore
#if os(macOS)
import CryptoKit

/// Adding and deleting single desk keys (design: "Adding and deleting keys"): the key list,
/// the Mac key files, the YubiKey through a fake ykman, and the relay sync.
final class DeskKeyTests: XCTestCase {
    var dir = URL(fileURLWithPath: "/tmp")
    var agentPID: Int32 = 0
    var sock = ""
    let pin = "975310"  // Not a part of any test serial, so a PIN in the ykman log is a real leak.
    let serial = "12345678"

    @discardableResult
    func sh(_ cmd: String) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", cmd]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        try p.run()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard done.wait(timeout: .now() + 60) == .success else {
            p.terminate()
            throw WireError("command timed out")
        }
        return (p.terminationStatus, text)
    }

    override func setUpWithError() throws {
        dir = URL(fileURLWithPath: "/tmp/sdkey-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        sock = dir.appendingPathComponent("agent.sock").path
        // An ssh-agent with stand-ins for YubiKey 9c and 9a, and a 9d key that is not loaded yet.
        let (st, out) = try sh("""
        ssh-keygen -q -t ecdsa -b 256 -N '' -C 'Public key for Digital Signature' -f \(dir.path)/k9c && \
        ssh-keygen -q -t ecdsa -b 256 -N '' -C 'Public key for PIV Authentication' -f \(dir.path)/k9a && \
        ssh-keygen -q -t ecdsa -b 256 -N '' -C 'Public key for Key Management' -f \(dir.path)/k9d && \
        echo \(serial) > \(dir.path)/serials && \
        eval $(ssh-agent -a \(sock) -s) >/dev/null && echo $SSH_AGENT_PID && \
        SSH_AUTH_SOCK=\(sock) ssh-add -q \(dir.path)/k9c \(dir.path)/k9a
        """)
        XCTAssertEqual(st, 0, out)
        agentPID = Int32(out.split(separator: "\n").first.map(String.init) ?? "0") ?? 0
        // The PEMs ykman writes: SPKI with the named curve. macOS ssh-keygen (LibreSSL) can write
        // the curve's full parameters instead, which ykman never does, so build them here.
        try writePEM(from: "k9d.pub", to: "new.pem")
        try writePEM(from: "k9a.pub", to: "export-9a.pem")
        try writePEM(from: "k9c.pub", to: "export-9c.pem")
        try writeFakeYkman()
        for slot in ["9a", "9c"] { FileManager.default.createFile(atPath: dir.appendingPathComponent("slot-\(slot)").path, contents: nil) }
        // One Yubico USB device, whatever is plugged into the Mac that runs the tests.
        YubiKeyManager.usbDeviceCount = { 1 }
    }

    override func tearDown() {
        YubiKeyManager.override = nil
        YubiKeyManager.usbDeviceCount = YubiKeyLoader.pluggedInCount
        if agentPID > 0 { kill(agentPID, SIGTERM) }
        try? FileManager.default.removeItem(at: dir)
    }

    func text(_ name: String) -> String { (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? "" }
    var log: String { text("ykman.log") }
    /// One line for each time ykman read a PIN from stdin.
    var pinReads: Int { text("pin.log").split(separator: "\n").count }
    /// One line (the PIN) for each time the desk loaded the YubiKey into the agent.
    var loads: [String] { text("load.log").split(separator: "\n").map(String.init) }

    /// Every ykman call but `list --serials` went to the one YubiKey (`--device <serial>`).
    func assertAllPinned(file: StaticString = #filePath, line: UInt = #line) {
        let calls = log.split(separator: "\n").filter { $0 != "has a tty" && $0 != "list --serials" }
        XCTAssertFalse(calls.isEmpty, "no ykman call", file: file, line: line)
        for c in calls { XCTAssertTrue(c.hasPrefix("--device \(serial) piv "), "not pinned: \(c)", file: file, line: line) }
    }

    /// Writes the public key of an OpenSSH P-256 `.pub` file as a named-curve SPKI PEM.
    func writePEM(from pub: String, to name: String) throws {
        let line = try String(contentsOf: dir.appendingPathComponent(pub), encoding: .utf8)
        let parts = line.split(separator: " ")
        let blob = try XCTUnwrap(parts.count >= 2 ? Data(base64Encoded: String(parts[1])) : nil)
        let point = try XCTUnwrap(DeskKeyRules.p256Point(fromSSHBlob: blob))
        let spki: [UInt8] = [0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
                             0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00]
        let b64 = (Data(spki) + point).base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        try "-----BEGIN PUBLIC KEY-----\n\(b64)\n-----END PUBLIC KEY-----\n"
            .write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8)
        XCTAssertEqual(DeskKeyRules.p256Point(fromPEM: try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)), point)
    }

    /// A fake ykman: logs its arguments, reads the PIN from stdin, and answers like ykman 5.
    /// A file slot-<slot> makes that slot hold a key; export-<slot>.pem is its public key.
    /// `serials` lists the YubiKeys plugged in, and --device must name the first.
    func writeFakeYkman() throws {
        let d = dir.path
        let script = """
        #!/bin/sh
        echo "$*" >> \(d)/ykman.log
        ( : < /dev/tty ) 2>/dev/null && echo "has a tty" >> \(d)/ykman.log
        if [ "$1" = "--device" ]; then
          [ "$2" = "$(head -n 1 \(d)/serials)" ] || { echo "Error: No YubiKey with serial $2." >&2; exit 1; }
          shift 2
        fi
        if [ "$1 $2" = "list --serials" ]; then cat \(d)/serials; exit 0; fi
        case "$1 $2 $3" in
        "piv keys export")
          if [ -f \(d)/export-$4.pem ]; then cat \(d)/export-$4.pem; exit 0; fi
          echo "Error: No key stored in slot $4." >&2; exit 1;;
        "piv keys info")
          if [ -f \(d)/slot-$4 ]; then echo "Key slot: $4"; exit 0; fi
          echo "Error: No key stored in slot $4." >&2; exit 1;;
        "piv certificates export")
          echo "Error: No certificate found." >&2; exit 1;;
        "piv keys generate")
          prev=; last=; for a in "$@"; do prev=$last; last=$a; done
          cp \(d)/new.pem "$last" && cp \(d)/new.pem \(d)/export-$prev.pem && touch \(d)/slot-$prev; exit 0;;
        "piv certificates generate"|"piv certificates delete")
          IFS= read -r p; echo "$p" > \(d)/stdin-pin; echo read >> \(d)/pin.log
          [ "$p" = \(pin) ] || { echo "Error: PIN verification failed." >&2; exit 1; }
          exit 0;;
        "piv keys delete")
          echo "Error: This command requires YubiKey 5.7 or later." >&2; exit 1;;
        esac
        echo "Error: unexpected" >&2; exit 2
        """
        let path = dir.appendingPathComponent("ykman").path
        try script.write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
        YubiKeyManager.override = path
    }

    /// A software stand-in for a Mac Secure Enclave key: a file where the blob would be.
    func manager(_ store: DeskStore, session: URLSession? = nil, transport: TransportSigner? = nil) -> DeskKeyManager {
        let t = transport ?? SoftwareTransport(key: P256.Signing.PrivateKey())
        let m = DeskKeyManager(store: store, agentSocket: sock, transport: { t }, session: session)
        m.pinTries = YubiKeyPINTries()
        m.makeEnclaveKey = { name in
            let k = P256.Signing.PrivateKey()
            try k.rawRepresentation.write(to: store.enclaveURL(name))
            let blob = SSHSignature.p256PublicKeyBlob(x963: k.publicKey.x963Representation)
            return .init(name: name, line: try SSHPublicKey(blob: blob).line(comment: "mac-se-\(name)"), source: .enclave)
        }
        // Like YubiKeyLoader.load: first the YubiKey leaves the agent (ssh-add -e), then a load
        // with the PIN. A wrong PIN fails, as ssh-add does, and leaves the agent without YubiKey
        // keys. The load shows 9a and 9c, and 9d once the fake ykman made a key there. With the
        // file empty-card, the YubiKey has no keys and the load fails. Each load is logged with
        // its PIN.
        m.loadYubiKey = { [dir, pin] tried, sock in
            let logURL = dir.appendingPathComponent("load.log")
            let old = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            try? (old + tried + "\n").write(to: logURL, atomically: true, encoding: .utf8)
            func sshAdd(_ args: [String]) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
                p.arguments = args
                p.environment = ["SSH_AUTH_SOCK": sock]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try? p.run()
                p.waitForEnd()
            }
            sshAdd(["-D"])
            guard tried == pin else { return "Incorrect PIN" }
            let exists = { (f: String) in FileManager.default.fileExists(atPath: dir.appendingPathComponent(f).path) }
            if exists("empty-card") { return "agent refused operation" }
            var keys = ["k9c", "k9a"]
            if exists("slot-9d") { keys.append("k9d") }
            sshAdd(["-q"] + keys.map { dir.appendingPathComponent($0).path })
            return nil
        }
        return m
    }

    func testMacKeyCreateAndDelete() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let m = manager(store)
        let out = try await m.createMacKey(kind: .login, label: "Work")
        XCTAssertTrue(out.ok, out.text)
        XCTAssertEqual(store.keys.map(\.name), ["mac-login-work"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.enclaveURL("mac-login-work").path))
        // The same name again is refused, and so is the ssh-ca kind.
        do { _ = try await m.createMacKey(kind: .login, label: "work"); XCTFail("made a duplicate") } catch {}
        do { _ = try await m.createMacKey(kind: .sshCA, label: ""); XCTFail("made a Mac ssh-ca key") } catch {}
        // A wrong typed name changes nothing.
        do { _ = try await m.deleteMacKey("mac-login-work", confirm: "mac-login"); XCTFail("deleted without the name") } catch {}
        XCTAssertEqual(store.keys.map(\.name), ["mac-login-work"])
        let del = try await m.deleteMacKey("mac-login-work", confirm: " mac-login-work ")
        XCTAssertTrue(del.ok, del.text)
        XCTAssertTrue(store.keys.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.enclaveURL("mac-login-work").path))
    }

    /// The real Secure Enclave: the blob file is the key, and deleting removes it.
    func testRealEnclaveKeyIsDestroyed() async throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("no Secure Enclave") }
        let (_, locked) = try sh("ioreg -n Root -d1 -a | grep -A1 IOConsoleLocked | tail -1")
        if locked.contains("<true/>") { throw XCTSkip("the screen is locked") }
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let m = manager(store)
        m.makeEnclaveKey = { name in try store.makeEnclaveKey(name, userCheck: false) }
        _ = try await m.createMacKey(kind: .git, label: "oss")
        XCTAssertNoThrow(try store.enclaveSign("mac-git-oss", Data("x".utf8), reason: "test"))
        _ = try await m.deleteMacKey("mac-git-oss", confirm: "mac-git-oss")
        XCTAssertThrowsError(try store.enclaveSign("mac-git-oss", Data("x".utf8), reason: "test"))
    }

    /// The last key stays while a relay is paired. A relay that cannot be reached is marked stale.
    func testLastKeyStaysAndUnreachableRelayIsStale() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let relay = Relay(name: "gone", url: URL(string: "http://127.0.0.1:9")!, key: Data(count: 32).base64URL)
        try store.saveRelays([relay])
        let m = manager(store)
        let made = try await m.createMacKey(kind: .git, label: "")
        XCTAssertEqual(made.sync.failed.keys.sorted(), ["gone"])
        XCTAssertEqual(store.relays.first?.keysStale, true)
        do { _ = try await m.deleteMacKey("mac-git", confirm: "mac-git"); XCTFail("deleted the last key") } catch {
            XCTAssertTrue("\(error)".contains("Unpair instead"), "\(error)")
        }
        XCTAssertEqual(store.keys.map(\.name), ["mac-git"])
    }

    func testAddAndRemoveYubiKeyKeys() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let m = manager(store)
        _ = try await m.addFromYubiKey("yk-git")
        _ = try await m.addFromYubiKey("yk-login")
        XCTAssertEqual(Set(store.keys.map(\.name)), ["yk-git", "yk-login"])
        do { _ = try await m.addFromYubiKey("yk-git"); XCTFail("added twice") } catch {}
        do { _ = try await m.addFromYubiKey("yk-ca"); XCTFail("added a key the agent does not show") } catch {}
        let out = try await m.removeYubiKeyKey("yk-git", confirm: "yk-git")
        XCTAssertTrue(out.message.contains("stays on the YubiKey"), out.text)
        XCTAssertEqual(store.keys.map(\.name), ["yk-login"])
        XCTAssertEqual(log, "", "removing a key must not touch the YubiKey")
    }

    /// Create on the YubiKey: only into an empty slot, the PIN on stdin and never in argv.
    func testCreateOnYubiKeyUsesAnEmptySlotAndThePINOnStdin() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let m = manager(store)
        let out = try await m.createOnYubiKey("yk-ca", pin: pin)
        XCTAssertTrue(out.ok, out.text)
        let k9d = try String(contentsOf: dir.appendingPathComponent("k9d.pub"), encoding: .utf8)
        XCTAssertEqual(store.keys.first { $0.name == "yk-ca" }?.blob, try SSHPublicKey(line: k9d).blob)
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("stdin-pin"), encoding: .utf8), pin + "\n")
        XCTAssertTrue(log.contains("--device \(serial) piv keys generate --algorithm ECCP256 --pin-policy ONCE --touch-policy ALWAYS 9d"), log)
        assertAllPinned()
        XCTAssertTrue(log.contains("piv certificates generate --subject CN=Agent Sign yk-ca 9d"), log)
        XCTAssertFalse(log.contains(pin), "the PIN reached the arguments: \(log)")
        XCTAssertFalse(log.contains("has a tty"), "ykman could read the terminal instead of stdin")
        XCTAssertFalse(log.contains("reset"))
        XCTAssertNotNil(m.agentYubiKeys()["yk-ca"])
    }

    func testCreateRefusesASlotThatHoldsAKey() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        FileManager.default.createFile(atPath: dir.appendingPathComponent("slot-9d").path, contents: nil)
        do { _ = try await manager(store).createOnYubiKey("yk-ca", pin: pin); XCTFail("wrote to a full slot") } catch {
            XCTAssertTrue("\(error)".contains("not empty"), "\(error)")
        }
        XCTAssertFalse(log.contains("generate"), log)
        XCTAssertTrue(store.keys.isEmpty)
        XCTAssertEqual(loads, [], "a full slot costs no PIN try")
    }

    /// No slot holds a key and the agent shows none, so no PIN can load this YubiKey.
    func testAnEmptyYubiKeyCostsNoPIN() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk")), m = manager(store)
        for slot in ["9a", "9c"] { try FileManager.default.removeItem(at: dir.appendingPathComponent("slot-\(slot)")) }
        try sh("SSH_AUTH_SOCK=\(sock) ssh-add -D")
        do { _ = try m.load(pin: pin); XCTFail("loaded") } catch {
            let end = KeyEnd("The YubiKey was not loaded", failed: error)
            XCTAssertTrue(end.words.command?.contains("--touch-policy ALWAYS 9a yk.pem && ykman piv certificates generate --subject \"CN=Agent Sign yk-login\" 9a") == true, "\(end)")
            XCTAssertEqual(end.next, .tryAgain)
        }
        do { _ = try await m.createOnYubiKey("yk-ca", pin: pin); XCTFail("made a key without a PIN check") } catch {
            XCTAssertTrue("\(error)".contains("first key by hand"), "\(error)")
        }
        XCTAssertEqual(loads, [])
        XCTAssertFalse(log.contains("generate"), log)
    }

    /// The PIN sheet: one try each time, and none after two bad ones.
    func testLoadTheYubiKey() throws {
        let m = manager(DeskStore(dir: dir.appendingPathComponent("desk")))
        func end(_ pin: String) -> KeyEnd {
            do { return try m.load(pin: pin).end } catch { return KeyEnd("The YubiKey was not loaded", failed: error) }
        }
        XCTAssertEqual(end("12").words.sentence, "A YubiKey PIN has 6 to 8 characters. This one was not tried.")
        XCTAssertEqual(end("654321").words.sentence, "That PIN did not work. 1 try left here. The YubiKey locks after 3 wrong PINs.")
        XCTAssertTrue(end(pin).isGood)
        XCTAssertEqual(end("654321").next, .tryAgain)
        for _ in 0..<2 {
            let blocked = end("654321")
            XCTAssertEqual(blocked.next, .nothing)
            XCTAssertEqual(blocked.words.command, "yk-load")
        }
        XCTAssertEqual(loads, ["654321", pin, "654321", "654321"])
        YubiKeyManager.usbDeviceCount = { 2 }
        XCTAssertEqual(end(pin).words.sentence, CardText.Keys.twoYubiKeys)
        XCTAssertEqual(loads.count, 4)
    }

    /// A key that Touch ID no longer opens gets a new one in its place, or stays when that fails.
    func testReplaceADeadMacKey() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk")), m = manager(store), make = m.makeEnclaveKey
        defer { Biometry.read = { Biometry.state(of: .init()) } }
        Biometry.read = { "old" }
        m.makeEnclaveKey = { name in
            var k = try make(name)
            (k.protection, k.biometry) = (.touchID, Biometry.state)
            return k
        }
        _ = try await m.createMacKey(kind: .git, label: "")
        let old = store.keys, file = try Data(contentsOf: store.enclaveURL("mac-git"))
        do { _ = try await m.replaceMacKey("mac-git"); XCTFail("replaced a key that works") } catch {}
        Biometry.read = { "new" }
        let good = m.makeEnclaveKey
        m.makeEnclaveKey = { _ in throw KeyError("no") }
        do { _ = try await m.replaceMacKey("mac-git"); XCTFail("made no key") } catch {}
        XCTAssertEqual(store.keys, old)
        XCTAssertEqual(try Data(contentsOf: store.enclaveURL("mac-git")), file)
        m.makeEnclaveKey = good
        let out = try await m.replaceMacKey("mac-git")
        XCTAssertEqual(store.keys.count, 1)
        XCTAssertNotEqual(store.keys[0].line, old[0].line)
        XCTAssertEqual(out.end.publicKey, store.keys[0].line)
        XCTAssertEqual(store.deadKeys(), [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.enclaveURL("mac-git").path + ".old"))
    }

    /// What the window says about the relays after a change.
    func testTheWordsAfterAChange() {
        var r = DeskKeyManager.SyncReport()
        func end() -> Words { DeskKeyManager.Outcome(ok: true, message: "", words: Words(.ok, "Made mac-git"), sync: r).end.words }
        XCTAssertNil(end().sentence)
        r.synced = ["vm", "build"]
        XCTAssertEqual(end().sentence, "Sent to build and vm.")
        r.failed = ["lab": "raw", "home": "key name mac-git is held by another device; the other keys were sent"]
        r.held = ["home": "mac-git"]
        XCTAssertEqual(end().sentence, "Sent to build and vm. Not sent to lab. Agent Sign tries again every 30 seconds. Another device on home has a key named mac-git. Delete or rename one of them.")
        XCTAssertEqual(r.problem("lab"), "raw.")
        r.troubles = ["lab": .clock]
        XCTAssertEqual(r.problem("lab"), "The clock of this device or of lab is wrong.")
        XCTAssertNil(r.problem("vm"))
    }

    func testOnlyAllowedYkmanCommandsRun() {
        XCTAssertNotEqual(YubiKeyManager.run(["piv", "reset", "-f"]).code, 0)
        XCTAssertNotEqual(YubiKeyManager.run(on: serial, ["piv", "reset", "-f"]).code, 0)
        XCTAssertNotEqual(YubiKeyManager.run(["piv", "keys", "delete", "9e"]).code, 0)
        XCTAssertNotEqual(YubiKeyManager.run(on: serial, ["piv", "keys", "delete", "9e"]).code, 0)
        // A piv command without --device, or an export anywhere but stdout, is refused too.
        XCTAssertNotEqual(YubiKeyManager.run(["piv", "keys", "delete", "9a"]).code, 0)
        XCTAssertNotEqual(YubiKeyManager.run(on: serial, ["piv", "keys", "export", "9a", "/tmp/x.pem"]).code, 0)
        XCTAssertNotEqual(YubiKeyManager.run(on: "12ab", ["piv", "keys", "info", "9a"]).code, 0)
        XCTAssertEqual(log, "", "a refused command reached ykman")
    }

    /// Delete from the YubiKey: refused while the setting is off; on firmware before 5.7 only the
    /// certificate goes, and the owner is told.
    func testDeleteFromYubiKeyNeedsTheSetting() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let m = manager(store)
        _ = try await m.addFromYubiKey("yk-login")
        _ = try await m.addFromYubiKey("yk-git")
        do {
            _ = try await m.deleteFromYubiKey("yk-login", confirm: "yk-login", pin: pin, allowed: false)
            XCTFail("deleted with the setting off")
        } catch {}
        XCTAssertEqual(log, "")
        XCTAssertEqual(store.keys.count, 2)
        do {
            _ = try await m.deleteFromYubiKey("yk-login", confirm: "yk-git", pin: pin, allowed: true)
            XCTFail("deleted without the name")
        } catch {}
        XCTAssertEqual(log, "")
        let out = try await m.deleteFromYubiKey("yk-login", confirm: "yk-login", pin: pin, allowed: true)
        XCTAssertTrue(out.message.contains("5.7"), out.text)
        XCTAssertEqual(store.keys.map(\.name), ["yk-git"])
        XCTAssertTrue(log.contains("--device \(serial) piv keys export 9a -"), log)
        XCTAssertTrue(log.contains("--device \(serial) piv certificates delete 9a"), log)
        XCTAssertTrue(log.contains("--device \(serial) piv keys delete 9a"), log)
        XCTAssertTrue(out.message.contains(serial), out.text)
        XCTAssertFalse(log.contains(pin), log)
        XCTAssertFalse(log.contains("reset"))
        assertAllPinned()
        // One PIN check before the delete, one reload after it.
        XCTAssertEqual(loads, [pin, pin])
    }

    /// Adds yk-login and yk-git from the agent, and clears the logs.
    func twoYubiKeyKeys(_ store: DeskStore, _ m: DeskKeyManager) async throws {
        _ = try await m.addFromYubiKey("yk-login")
        _ = try await m.addFromYubiKey("yk-git")
        for f in ["ykman.log", "load.log", "pin.log"] { try? FileManager.default.removeItem(at: dir.appendingPathComponent(f)) }
    }

    func assertNothingDeleted(_ store: DeskStore, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(log.contains("delete"), "ykman deleted: \(log)", file: file, line: line)
        XCTAssertEqual(Set(store.keys.map(\.name)), ["yk-login", "yk-git"], file: file, line: line)
    }

    /// The slot holds another key than keys.json (a backup YubiKey, say): refused before the PIN.
    func testDeleteRefusedWhenTheSlotHoldsAnotherKey() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let m = manager(store)
        try await twoYubiKeyKeys(store, m)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("export-9a.pem"))
        try FileManager.default.copyItem(at: dir.appendingPathComponent("export-9c.pem"), to: dir.appendingPathComponent("export-9a.pem"))
        do {
            _ = try await m.deleteFromYubiKey("yk-login", confirm: "yk-login", pin: pin, allowed: true)
            XCTFail("deleted another key")
        } catch {
            XCTAssertTrue("\(error)".contains("another key"), "\(error)")
        }
        assertNothingDeleted(store)
        XCTAssertTrue(log.contains("--device \(serial) piv keys export 9a -"), log)
        XCTAssertEqual(loads, [], "the PIN was used")
        XCTAssertEqual(pinReads, 0)
        assertAllPinned()
        // An empty slot is refused the same way.
        try FileManager.default.removeItem(at: dir.appendingPathComponent("export-9a.pem"))
        do { _ = try await m.deleteFromYubiKey("yk-login", confirm: "yk-login", pin: pin, allowed: true); XCTFail("deleted") } catch {}
        assertNothingDeleted(store)
    }

    /// Two YubiKeys (by serial or by USB count), or a YubiKey other than the confirmed one: refused.
    func testDeleteRefusedWithTwoYubiKeys() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let m = manager(store)
        try await twoYubiKeyKeys(store, m)
        try "\(serial)\n87654321\n".write(to: dir.appendingPathComponent("serials"), atomically: true, encoding: .utf8)
        do {
            _ = try await m.deleteFromYubiKey("yk-login", confirm: "yk-login", pin: pin, allowed: true)
            XCTFail("deleted with two YubiKeys")
        } catch {
            XCTAssertTrue("\(error)".contains("More than one YubiKey"), "\(error)")
        }
        XCTAssertEqual(log, "list --serials\n", "only the serial list may run")
        // ykman lists one serial, but two Yubico devices are plugged in.
        try "\(serial)\n".write(to: dir.appendingPathComponent("serials"), atomically: true, encoding: .utf8)
        YubiKeyManager.usbDeviceCount = { 2 }
        do { _ = try await m.deleteFromYubiKey("yk-login", confirm: "yk-login", pin: pin, allowed: true); XCTFail("deleted") } catch {}
        YubiKeyManager.usbDeviceCount = { 1 }
        // No serial at all.
        try "".write(to: dir.appendingPathComponent("serials"), atomically: true, encoding: .utf8)
        do { _ = try await m.deleteFromYubiKey("yk-login", confirm: "yk-login", pin: pin, allowed: true); XCTFail("deleted") } catch {}
        // The owner confirmed another YubiKey than the one plugged in now.
        try "\(serial)\n".write(to: dir.appendingPathComponent("serials"), atomically: true, encoding: .utf8)
        do {
            _ = try await m.deleteFromYubiKey("yk-login", confirm: "yk-login", pin: pin, allowed: true, serial: "99999999")
            XCTFail("deleted on another YubiKey")
        } catch {
            XCTAssertTrue("\(error)".contains("not the one you confirmed"), "\(error)")
        }
        assertNothingDeleted(store)
        XCTAssertEqual(loads, [])
        // A slot Agent Sign never held is refused before ykman runs.
        _ = try await m.removeYubiKeyKey("yk-git", confirm: "yk-git")
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("ykman.log"))
        do { _ = try await m.deleteFromYubiKey("yk-git", confirm: "yk-git", pin: pin, allowed: true); XCTFail("deleted") } catch {
            XCTAssertTrue("\(error)".contains("no key named"), "\(error)")
        }
        XCTAssertEqual(log, "")
    }

    /// A wrong PIN: one PIN try (the check), then nothing else uses the PIN, and no reload.
    func testWrongPINUsesOneTryAndNoReload() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let m = manager(store)
        try await twoYubiKeyKeys(store, m)
        do {
            _ = try await m.deleteFromYubiKey("yk-login", confirm: "yk-login", pin: "654321", allowed: true)
            XCTFail("deleted with a wrong PIN")
        } catch {
            XCTAssertTrue("\(error)".contains("did not try the PIN again"), "\(error)")
        }
        XCTAssertEqual(loads, ["654321"])
        XCTAssertEqual(pinReads, 0)
        assertNothingDeleted(store)
        // The failed load emptied the agent, as ssh-add -e does. Create checks the PIN anyway:
        // one try, and no ykman write.
        XCTAssertTrue(m.agentYubiKeys().isEmpty, "the fake loader must empty the agent")
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("load.log"))
        try? FileManager.default.removeItem(at: dir.appendingPathComponent("ykman.log"))
        do { _ = try await m.createOnYubiKey("yk-ca", pin: "654321"); XCTFail("made a key with a wrong PIN") } catch {
            XCTAssertTrue("\(error)".contains("did not try the PIN again"), "\(error)")
        }
        XCTAssertEqual(loads, ["654321"])
        XCTAssertEqual(pinReads, 0)
        XCTAssertFalse(log.contains("generate"), log)
        XCTAssertFalse(log.contains("delete"), log)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("slot-9d").path))
        XCTAssertNil(store.keys.first { $0.name == "yk-ca" })
    }

    /// After a wrong PIN the agent shows no YubiKey keys (the load ran ssh-add -e first), and
    /// the message says so and how to load the YubiKey again.
    func testWrongPINSaysTheAgentWasUnloaded() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let m = manager(store)
        try await twoYubiKeyKeys(store, m)
        XCTAssertFalse(m.agentYubiKeys().isEmpty)
        do {
            _ = try await m.deleteFromYubiKey("yk-login", confirm: "yk-login", pin: "654321", allowed: true)
            XCTFail("deleted with a wrong PIN")
        } catch {
            let e = "\(error)"
            XCTAssertTrue(e.contains("unloaded the YubiKey from the ssh-agent"), e)
            XCTAssertTrue(e.contains("yk-load"), e)
            XCTAssertFalse(e.contains("Nothing changed"), e)
        }
        XCTAssertTrue(m.agentYubiKeys().isEmpty)
        assertNothingDeleted(store)
    }

    /// A YubiKey with no keys cannot load, so the PIN cannot be checked: create stops before any
    /// ykman write, and says to make the first key by hand.
    func testCreateOnAYubiKeyWithNoKeysStops() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let m = manager(store)
        FileManager.default.createFile(atPath: dir.appendingPathComponent("empty-card").path, contents: nil)
        do { _ = try await m.createOnYubiKey("yk-ca", pin: pin); XCTFail("made a key without a PIN check") } catch {
            XCTAssertTrue("\(error)".contains("first key by hand"), "\(error)")
        }
        XCTAssertEqual(loads, [pin])
        XCTAssertFalse(log.contains("generate"), log)
        XCTAssertFalse(log.contains("certificates generate"), log)
        XCTAssertTrue(store.keys.isEmpty)
    }

    /// A keys.json that cannot be read, or holds no keys, is never sent. The relay stays stale.
    func testSyncNeverSendsAnUnreadableOrEmptyKeySet() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        var relay = Relay(name: "r", url: URL(string: "http://127.0.0.1:9")!, key: Data(count: 32).base64URL)
        relay.keysStale = true
        try store.saveRelays([relay])
        let m = manager(store)
        let keysURL = store.dir.appendingPathComponent("keys.json")
        try Data("{not json".utf8).write(to: keysURL)
        let bad = await m.sync(onlyStale: true)
        XCTAssertEqual(bad.synced, [])
        XCTAssertTrue(bad.failed["r"]?.contains("cannot be read") == true, "\(bad.failed)")
        XCTAssertEqual(store.relays.first?.keysStale, true)
        XCTAssertEqual(try Data(contentsOf: keysURL), Data("{not json".utf8))
        try store.saveKeys([])
        let empty = await m.sync(onlyStale: true)
        XCTAssertTrue(empty.failed["r"]?.contains("no keys") == true, "\(empty.failed)")
        XCTAssertEqual(store.relays.first?.keysStale, true)
    }

    /// A new Mac key never writes over a key file, and a keys.json that cannot be read stays.
    func testMacKeyCreateRefusesAnExistingFileAndABadKeysFile() async throws {
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let m = manager(store)
        let url = store.enclaveURL("mac-login-x")
        try Data("old key".utf8).write(to: url)
        do { _ = try await m.createMacKey(kind: .login, label: "x"); XCTFail("wrote over a key file") } catch {
            XCTAssertTrue("\(error)".contains("already exists"), "\(error)")
        }
        XCTAssertEqual(try Data(contentsOf: url), Data("old key".utf8))
        XCTAssertTrue(store.keys.isEmpty)
        let keysURL = store.dir.appendingPathComponent("keys.json")
        try Data("{not json".utf8).write(to: keysURL)
        do { _ = try await m.createMacKey(kind: .git, label: ""); XCTFail("wrote over keys.json") } catch {}
        XCTAssertEqual(try Data(contentsOf: keysURL), Data("{not json".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.enclaveURL("mac-git").path))
    }

    /// The relay takes each change (POST /v1/keys), and ssh clients see it at once. A stale
    /// relay is sent the keys again by the poll loop.
    func testKeyChangesReachTheRelay() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let relayBin = env["AGENT_SIGN_RELAY_BIN"] else { throw XCTSkip("AGENT_SIGN_RELAY_BIN is not set") }
        let port = try freePort()
        let base = "http://127.0.0.1:\(port)"
        let run = dir.appendingPathComponent("run").path
        try FileManager.default.createDirectory(atPath: run, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("state"), withIntermediateDirectories: true)
        try """
        {"name":"keys-test","url":"\(base)","listen":"127.0.0.1:\(port)","allow_from":[],"ntfy_url":"",
         "timeout_seconds":30,"rate":{"max":20,"window_seconds":600}}
        """.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let daemon = Process()
        daemon.executableURL = URL(fileURLWithPath: relayBin)
        daemon.arguments = ["serve", "-config", dir.appendingPathComponent("config.json").path,
                            "-state", dir.appendingPathComponent("state").path, "-run", run]
        daemon.standardOutput = FileHandle.nullDevice
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        defer { daemon.stop() }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: run + "/control.sock") {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let (_, out) = try sh("\(relayBin) pair -run \(run)")
        let l = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("agentsign://") }.map(String.init))
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(string: l)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let relay = Relay(name: "keys-test", url: URL(string: base)!, key: try XCTUnwrap(q["key"]))
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let t = SoftwareTransport(key: P256.Signing.PrivateKey())
        let m = manager(store, transport: t)
        _ = try await m.addFromYubiKey("yk-git")
        let git = try XCTUnwrap(store.keys.first)
        _ = try await RelayClient(relay: relay, signer: t).pair(code: try XCTUnwrap(q["code"]), device: "mac-desk", apnsToken: "",
                                                                apnsEnv: "development", keys: ["yk-git": git.line],
                                                                transportKey: t.publicPoint!)
        try store.saveRelays([relay])
        func listed() throws -> String { try sh("SSH_AUTH_SOCK=\(run)/agent.sock ssh-add -L").1 }
        func b64(_ line: String) -> String { String(line.split(separator: " ")[1]) }

        let made = try await m.createMacKey(kind: .login, label: "lab")
        XCTAssertEqual(made.sync.synced, ["keys-test"], made.text)
        XCTAssertNil(store.relays.first?.keysStale)
        let lab = try XCTUnwrap(store.keys.first { $0.name == "mac-login-lab" })
        XCTAssertTrue(try listed().contains(b64(lab.line)))

        let gone = try await m.removeYubiKeyKey("yk-git", confirm: "yk-git")
        XCTAssertEqual(gone.sync.synced, ["keys-test"], gone.text)
        XCTAssertFalse(try listed().contains(b64(git.line)))

        // A relay marked stale gets the keys on the next poll.
        var r = store.relays
        r[0].keysStale = true
        try store.saveRelays(r)
        let desk = DeskSigner(store: store, agent: AgentClient(socketPath: sock), approver: DeskTests.Auto(approve: false), transport: t)
        let lines = await desk.pollOnce()
        XCTAssertTrue(lines.contains("keys-test: keys sent"), "\(lines)")
        XCTAssertNil(store.relays.first?.keysStale)
    }
}
#endif

// Pure Foundation: these run on Linux too (they need only KeyNames.swift and DeskKeyRules.swift).

/// The ykman allow-list: each command in its exact shape, nothing else.
final class DeskKeyRulesArgsTests: XCTestCase {
    let dev = ["--device", "12345678"]

    func testTheDesksOwnCommandsAreAllowed() {
        let tmp = DeskKeyRules.tempPEM().path
        XCTAssertTrue(DeskKeyRules.ykmanArgsAllowed(["list", "--serials"]))
        for slot in KeyNames.yubiKeySlots {
            let s = slot.slot
            for c in [["piv", "keys", "info", s], ["piv", "keys", "export", s, "-"], ["piv", "keys", "delete", s],
                      ["piv", "certificates", "export", s, "-"], ["piv", "certificates", "delete", s],
                      ["piv", "keys", "generate", "--algorithm", "ECCP256", "--pin-policy", "ONCE", "--touch-policy", "ALWAYS", s, tmp],
                      ["piv", "certificates", "generate", "--subject", DeskKeyRules.certificateSubject(slot), s, tmp]] {
                XCTAssertTrue(DeskKeyRules.ykmanArgsAllowed(dev + c), "\(c)")
            }
        }
    }

    func testAnyOtherTokenIsRefused() {
        let tmp = DeskKeyRules.tempPEM().path
        let gen = ["piv", "keys", "generate", "--algorithm", "ECCP256", "--pin-policy", "ONCE", "--touch-policy", "ALWAYS", "9a", tmp]
        let cert = ["piv", "certificates", "generate", "--subject", "CN=Agent Sign yk-login", "9a", tmp]
        let refused: [[String]] = [
            ["list"], ["list", "--serials", "-v"], ["--device", "12345678", "list", "--serials"],
            ["piv", "keys", "info", "9a"],                                        // no --device
            ["--device", "12ab", "piv", "keys", "info", "9a"],                    // not a serial
            dev + ["piv", "reset", "-f"], dev + ["piv", "reset"],
            dev + ["piv", "keys", "info", "9e"], dev + ["piv", "keys", "delete", "card-auth"],
            dev + ["piv", "keys", "delete", "authentication"], dev + ["piv", "keys", "delete", "9A"],
            dev + ["piv", "keys", "info", "9a", "9e"], dev + ["piv", "keys", "info", "9a", "--device", "1"],
            dev + ["piv", "keys", "export", "9a", "/tmp/x.pem"], dev + ["piv", "keys", "export", "9a"],
            dev + ["piv", "keys", "delete", "9a", "-P", "123456"], dev + ["piv", "keys", "delete", "-P", "123456", "9a"],
            dev + ["piv", "certificates", "delete", "9a", "--pin", "123456"],
            dev + ["piv", "certificates", "delete", "9a", "-m", "010203"],
            dev + ["piv", "certificates", "delete", "9a", "--management-key", "010203"],
            dev + ["piv", "keys", "generate", "9a", tmp],                         // flags left out
            dev + Array(gen.dropLast()) + ["/tmp/x.pem"],                         // another file
            dev + Array(gen.dropLast()) + ["-"],
            dev + Array(gen.dropLast(2)) + ["9e", tmp],
            dev + gen.map { $0 == "ONCE" ? "NEVER" : $0 },                        // another value
            dev + gen.map { $0 == "ECCP256" ? "RSA2048" : $0 },
            dev + gen + ["-P", "123456"],
            dev + Array(gen.prefix(3)) + ["-P", "123456"] + Array(gen.dropFirst(3)),
            dev + Array(gen.prefix(3)) + ["-m", "010203"] + Array(gen.dropFirst(3)),
            dev + cert.map { $0 == "CN=Agent Sign yk-login" ? "CN=evil" : $0 },     // another subject
            dev + cert.map { $0 == "CN=Agent Sign yk-login" ? "CN=Agent Sign yk-git" : $0 },
            dev + cert + ["--pin", "123456"],
            dev + ["piv", "access", "change-pin"], dev + ["piv", "info"], dev + ["oath", "reset"],
            dev + ["piv", "objects", "export", "9a", "-"],
        ]
        for c in refused { XCTAssertFalse(DeskKeyRules.ykmanArgsAllowed(c), "allowed: \(c)") }
    }

    func testTempPEMPathIsFixed() {
        let p = DeskKeyRules.tempPEM()
        XCTAssertTrue(DeskKeyRules.isTempPEM(p.path))
        let dir = FileManager.default.temporaryDirectory
        for bad in ["/tmp/agent-sign-x.pem", dir.appendingPathComponent("agent-sign-.pem").path,
                    dir.appendingPathComponent("agent-sign-\(UUID().uuidString.lowercased()).pem").path,
                    dir.appendingPathComponent("x/agent-sign-\(UUID().uuidString).pem").path,
                    dir.appendingPathComponent("agent-sign-\(UUID().uuidString).pem.txt").path,
                    p.path + "/../x", "-"] {
            XCTAssertFalse(DeskKeyRules.isTempPEM(bad), bad)
        }
    }
}
