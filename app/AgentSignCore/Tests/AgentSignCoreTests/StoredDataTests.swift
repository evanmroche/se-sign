#if os(macOS)
import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// What both devices store. The old files here came from the version before.
final class StoredDataTests: XCTestCase {
    private var dir: URL!
    private var suite = ""
    private var defaults: UserDefaults!
    private let print1 = "SHA256:AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE", print2 = "SHA256:AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("stored-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suite = "agent-sign-test-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        (Store.testDefaults, Store.testFolder) = (defaults, dir)
        Biometry.read = { nil }
    }

    override func tearDown() {
        (Store.testDefaults, Store.testFolder) = (nil, nil)
        defaults.removePersistentDomain(forName: suite)
        // The system leaves an empty file.
        defaults.synchronize()
        try? FileManager.default.removeItem(atPath: NSHomeDirectory() + "/Library/Preferences/\(suite).plist")
        try? FileManager.default.removeItem(at: dir)
        Biometry.read = { Biometry.state(of: .init()) }
    }

    private func write(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: dir.appendingPathComponent(name)) }
    private func read<T: Decodable>(_ name: String, _ t: T.Type) throws -> T {
        try JSONDecoder().decode(t, from: Data(contentsOf: dir.appendingPathComponent(name)))
    }
    private func line(_ n: Int, _ at: Date? = nil) -> HistoryEntry { HistoryEntry(date: at ?? now, .oldLine("line \(n)")) }

    // MARK: Old files

    private let oldKeys = #"""
    [
      {
        "line" : "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBGsX0fLhLEJH+Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT+NC4v4af5uO5+tKfA+eFivOM1drMV7Oy7ZAaDe\/UfU= mac-se-mac-git",
        "name" : "mac-git",
        "protection" : "touch-id",
        "source" : "enclave"
      },
      {
        "line" : "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBGsX0fLhLEJH+Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT+NC4v4af5uO5+tKfA+eFivOM1drMV7Oy7ZAaDe\/UfU= yk",
        "name" : "yk-login",
        "source" : "agent"
      }
    ]
    """#
    private let oldRelays = #"[{"device":"mac-desk","key":"BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc","keysStale":true,"name":"vm","paired":781692800,"url":"https:\/\/vm.example.com"}]"#

    func testOldDeskFilesLoadWithNoAction() throws {
        try write("keys.json", oldKeys)
        try write("relays.json", oldRelays)
        try write("pins.json", #"{"\#(print1)":"server"}"#)
        try write("device", "mac-desk\n")
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        let s = DeskStore(dir: dir)
        XCTAssertEqual(s.keys.map(\.name), ["mac-git", "yk-login"])
        XCTAssertEqual(s.relays.map(\.device), ["mac-desk"])
        XCTAssertEqual(s.hosts.names, [print1: "server"])
        XCTAssertNil(s.hosts.info[print1], "an old pin has no facts")
        XCTAssertEqual(s.data, DeskData())
        XCTAssertEqual(s.history.entries(), [])
        XCTAssertNil(s.unreadableFile)
        Biometry.read = { "another finger" }
        XCTAssertEqual(s.deadKeys(), [], "a state that is not known is not a change")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), before, "reading writes nothing")
    }

    /// The files that a version before this one reads keep their form.
    func testAnOlderDeskReadsTheNewFiles() throws {
        struct OldKey: Decodable { var name, line: String; var source, protection: String? }
        try write("keys.json", oldKeys)
        try write("pins.json", #"{"\#(print1)":"server"}"#)
        let s = DeskStore(dir: dir)
        Biometry.read = { "finger" }
        s.noteKeyWorks(s.keys[0])
        XCTAssertEqual(s.keys[0].biometry, "finger")
        XCTAssertEqual(try s.trust(print2, as: " db-01 ", relay: "vm"), [])
        XCTAssertEqual(try read("keys.json", [OldKey].self).map(\.name), ["mac-git", "yk-login"])
        XCTAssertEqual(try read("pins.json", [String: String].self), [print1: "server", print2: "db-01"])
        XCTAssertEqual(s.hosts.info[print2]?.relay, "vm")
        XCTAssertNotNil(s.hosts.info[print2]?.trusted)

        // The older desk trusts, renames and removes: it writes the names alone.
        try s.updateHosts { $0.noteNamed(print2) }
        try s.savePins([print1: "server", print2: "db-02"])
        XCTAssertEqual(s.hosts.info[print2], PinInfo(namedHostKey: true), "the date was for another name")
        try s.savePins([print1: "server"])
        XCTAssertNil(s.hosts.info[print2])
        try s.updateHosts { $0.noteNamed(print1) }
        XCTAssertEqual(try read("pins-info.json", [String: TrustedHosts.Fact].self).keys.sorted(), [print1])
    }

    func testOldAppGroupLoadsWithNoAction() throws {
        defaults.set(Data(#"[{"keysStale":true,"paired":781692800,"url":"https:\/\/vm.example.com","key":"BwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwcHBwc","name":"vm"}]"#.utf8), forKey: "relays")
        defaults.set(Data(#"{"SHA256:x":"server"}"#.utf8), forKey: "hostPins")
        defaults.set(["24 Dec 17:56:03 Paired vm", "24 Dec 17:55:00 Denied ssh login root@server (vm)"], forKey: "history")
        XCTAssertEqual(Store.relays.map(\.name), ["vm"])
        XCTAssertNil(Store.relays[0].device)
        XCTAssertEqual(Store.relayRecords, [:])
        XCTAssertEqual(Store.hostPins, ["SHA256:x": "server"])
        XCTAssertNil(Store.hosts.info["SHA256:x"])
        XCTAssertNil(Store.checkContext().pinInfo["SHA256:x"])
        XCTAssertEqual(Store.openAccess(), [])
        XCTAssertNil(Store.deviceName)
        XCTAssertEqual(Store.deadKeys(["login"]), [])
        XCTAssertEqual(Store.history, ["24 Dec 17:56:03 Paired vm", "24 Dec 17:55:00 Denied ssh login root@server (vm)"])
        XCTAssertEqual(Store.entries.map(\.id), Store.entries.map(\.id), "the lines moved once")

        // An older app ran again after this one. Its lines come too, after the ones from before.
        defaults.set(["25 Dec 08:00:00 Paired b"], forKey: "history")
        XCTAssertEqual(Store.history.map { String($0.suffix(9)) }, [" Paired b", "Paired vm", "rver (vm)"])
    }

    func testAnOlderAppReadsTheNewAppGroup() throws {
        try Store.trust("SHA256:x", as: "server", relay: "vm")
        // The version before this one decodes exactly this.
        let names = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(defaults.data(forKey: "hostPins")))
        XCTAssertEqual(names, ["SHA256:x": "server"])
        XCTAssertNil(defaults.stringArray(forKey: "history"))
        XCTAssertEqual(Store.hosts.info["SHA256:x"]?.relay, "vm")
        // The old way to trust: a new name map.
        Store.hostPins["SHA256:y"] = "db"
        XCTAssertNotNil(Store.hosts.info["SHA256:y"]?.trusted)
        XCTAssertEqual(Store.hosts.info["SHA256:x"]?.relay, "vm", "the other key keeps its facts")
    }

    // MARK: Damaged files

    func testADamagedFileIsNamedAndNotReplaced() throws {
        try write("pins.json", "{ not json")
        let s = DeskStore(dir: dir)
        XCTAssertEqual(s.unreadableFile, dir.appendingPathComponent("pins.json").path)
        XCTAssertThrowsError(try s.trust(print1, as: "server"))
        XCTAssertThrowsError(try s.removeHosts([print1]))
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("pins.json"), encoding: .utf8), "{ not json")
        XCTAssertEqual(s.history.entries(), [], "nothing happened, so the history says nothing")
        try write("relays.json", "[]x")
        XCTAssertEqual(s.unreadableFile, dir.appendingPathComponent("relays.json").path)
    }

    func testDamagedFactsDoNotCostAPin() throws {
        try write("pins.json", #"{"\#(print1)":"server"}"#)
        try write("pins-info.json", "[1, 2")
        try write("desk-state.json", #"{"relays": 5, "access": [{"id":"a","relay":"vm","rk":"1","key":"yk-ca","until":900000000}], "update": "x"}"#)
        let s = DeskStore(dir: dir)
        XCTAssertNil(s.unreadableFile)
        XCTAssertEqual(s.hosts.names, [print1: "server"])
        XCTAssertEqual(s.data.access.map(\.id), ["a"], "one damaged part does not cost the others")
        try s.trust(print2, as: "db")
        XCTAssertEqual(s.hosts.names.count, 2)
        XCTAssertEqual(s.hosts.info.keys.sorted(), [print2])
    }

    func testADamagedHistoryMovesAside() throws {
        let f = HistoryFile(dir.appendingPathComponent("history.json"))
        try write("history.json", "garbage")
        XCTAssertEqual(f.entries(), [])
        try f.add([line(1)])
        XCTAssertEqual(f.entries(), [line(1)].map { e in var e = e; e.id = f.entries()[0].id; return e })
        XCTAssertEqual(try String(contentsOf: dir.appendingPathComponent("history.json.damaged"), encoding: .utf8), "garbage")
    }

    /// As before the first unlock after a start: the file is there, and it cannot be read.
    func testAHistoryThatCannotBeReadNowStays() throws {
        let f = HistoryFile(dir.appendingPathComponent("history.json"))
        try f.add([line(1)])
        let path = dir.appendingPathComponent("history.json").path
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: path)
        XCTAssertThrowsError(try f.add([line(2)]))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        XCTAssertEqual(f.entries().count, 1)
    }

    // MARK: History

    func testTheHistoryKeeps500() throws {
        let f = HistoryFile(dir.appendingPathComponent("history.json"))
        try f.add((1...500).map { line($0) })
        XCTAssertEqual(f.entries().count, 500)
        let last = line(501, Date(timeIntervalSince1970: 1_800_000_000.123))
        try f.add([last])
        let all = f.entries()
        XCTAssertEqual(all.count, 500)
        XCTAssertEqual(all.first, last, "the newest comes first, with its exact time")
        XCTAssertEqual(all.last?.content, .oldLine("line 2"))
    }

    /// A newer version can store something that this one does not know.
    func testAnUnknownEntryStaysInTheFile() throws {
        let f = HistoryFile(dir.appendingPathComponent("history.json"))
        try write("history.json", #"[{"id":"x","content":{"dream":{}},"date":1}]"#)
        try f.add([line(1)])
        XCTAssertEqual(f.entries().map(\.content), [.oldLine("line 1")])
        XCTAssertTrue(try String(contentsOf: dir.appendingPathComponent("history.json"), encoding: .utf8).contains("dream"))
    }

    func testExportKeepsWhatTheRelaySaidApart() throws {
        let q = DeskQueueTests()
        let h = FakeRelays.Host()
        q.add("a", to: h, subject: "Fix it")
        var r = try XCTUnwrap(h.requests[rid("a")])
        r.caller = .init(user: "ops", cmdline: "git \u{202e}x\ny", chain: ["git", "bash"])
        let relay = Relay(name: "vm", url: URL(string: "https://vm.test")!, key: h.key.publicKey.rawRepresentation.base64URL)
        r.relay = "vm"
        let v = Checks.review(r, relay: relay, context: CheckContext(keyBlobs: ["mac-git": try XCTUnwrap(Data(base64Encoded: r.publicKey))], hostPins: [:]))
        XCTAssertEqual(v.status, .approvable)
        let e = HistoryEntry(date: now, v, request: r, relay: relay, result: .approved, asked: now, words: .mac)
        let text = CardText.export([e, HistoryEntry(date: now, .event(.paired, "vm")), HistoryEntry(date: now, .oldLine("1 Dec 10:00:00 Old"))],
                                   withKey: true, timeZone: TimeZone(identifier: "UTC")!)
        let lines = text.components(separatedBy: "\n")
        XCTAssertTrue(lines[0].hasPrefix("2027-01-15 08:00:00 "), lines[0])
        XCTAssertEqual(lines[1], "  Approved with mac-git, vm")
        let claims = try XCTUnwrap(lines.firstIndex(of: "  Reported details. A program on vm can change these."), text)
        XCTAssertGreaterThan(try XCTUnwrap(lines.firstIndex { $0.contains("bash, git") }), claims)
        XCTAssertLessThan(try XCTUnwrap(lines.firstIndex(of: "  From: ops on vm"), text), claims, "the relay signed this one")
        XCTAssertTrue(text.contains("\n2027-01-15 08:00:00 Paired vm\n\n1 Dec 10:00:00 Old\n"), text)
        XCTAssertFalse(text.contains("\u{202e}"))
    }

    // MARK: Trusted hosts

    func testTrustedHosts() throws {
        var h = TrustedHosts()
        h.trust("a", as: "web", relay: "vm", at: now)
        h.noteNamed("a")
        h.noteNamed("nobody")
        h.rename(["a", "nobody"], to: "web-01")
        XCTAssertEqual(h.names, ["a": "web-01"])
        XCTAssertEqual(h.info, ["a": PinInfo(trusted: now, relay: "vm", namedHostKey: true)])
        h.trust("b", as: "WEB-01.", at: now)
        XCTAssertEqual(h.others(named: "web-01", than: "a"), ["b"])
        h.trust("a", as: "web", at: now + 5)
        XCTAssertEqual(h.info["a"], PinInfo(trusted: now + 5, namedHostKey: true), "what the server did belongs to its key")
        h.remove(["a"])
        XCTAssertEqual(h.info.keys.sorted(), ["b"])
        for bad in ["", " ", "a b", "sеrver", String(repeating: "a", count: 254)] { XCTAssertThrowsError(try TrustedHosts.typedName(bad), bad) }
        XCTAssertTrue(TrustedHosts.isFingerprint(print1))
        for bad in [String(print1.dropLast()), "MD5:aa", "SHA256:", print1 + "A"] { XCTAssertFalse(TrustedHosts.isFingerprint(bad), bad) }
    }

    func testAnEmptyNameChangesNothing() throws {
        try Store.trust("SHA256:x", as: "server", relay: nil)
        XCTAssertThrowsError(try Store.renameHost(["SHA256:x"], to: "a b"))
        try Store.renameHost(["SHA256:x"], to: "web")
        XCTAssertEqual(Store.hostPins, ["SHA256:x": "web"])
        try Store.removeHosts(["SHA256:x", "SHA256:none"])
        XCTAssertEqual(Store.hostPins, [:])
        XCTAssertEqual(Store.entries.map(\.content), [.event(.removedHost, "web"), .event(.trusted, "server")])
    }

    // MARK: Relays

    func testARelayRecordIsWrittenOnlyWithNews() throws {
        let relay = Relay(name: "vm", url: URL(string: "https://vm.test")!, key: Data(repeating: 7, count: 32).base64URL)
        Store.noteAnswer(relay.rk, at: now)
        XCTAssertEqual(Store.relayRecords, [:], "not a relay that is not paired")
        Store.save(relay)
        func record() -> RelayRecord? { Store.relayRecords[relay.rk] }
        Store.noteAnswer(relay.rk, at: now)
        Store.noteAnswer(relay.rk, at: now + 59)
        XCTAssertEqual(record()?.lastAnswer, now)
        Store.noteAnswer(relay.rk, at: now + 60)
        XCTAssertEqual(record()?.lastAnswer, now + 60)

        var lost = RelayError("Cannot reach vm: timed out")
        lost.unreachable = true
        Store.noteFault(relay.rk, lost, answered: now + 90, at: now + 100)
        lost.description = "Cannot reach vm: no route"
        Store.noteFault(relay.rk, lost, at: now + 110)
        XCTAssertEqual(record()?.lastAnswer, now + 90)
        XCTAssertEqual(record()?.fault?.since, now + 100, "the same trouble goes on")
        XCTAssertEqual(record()?.fault?.trouble(relay: "vm"), .notReached)
        Store.noteFault(relay.rk, CancellationError(), at: now + 115)
        XCTAssertEqual(record()?.fault?.trouble(relay: "vm"), .notReached)

        Store.noteFault(relay.rk, RelayError("unauthorized", status: 401), at: now + 120)
        XCTAssertEqual(record()?.fault?.trouble(relay: "vm"), .unpaired)
        XCTAssertEqual(record()?.lastAnswer, now + 120, "a signed error is an answer")
        var proxy = RelayError("vm answered without a valid relay signature (HTTP 502)", status: 502)
        proxy.unsigned = true
        Store.noteFault(relay.rk, proxy, at: now + 130)
        XCTAssertEqual(record()?.fault?.trouble(relay: "vm"), .behindProxy)
        XCTAssertEqual(record()?.lastAnswer, now + 120)

        XCTAssertNil(record()?.unsentKeys(["login": "a"]))
        Store.noteSentKeys(relay.rk, ["login": "a", "git": "b"])
        XCTAssertEqual(record()?.unsentKeys(["login": "a", "git": "new", "ssh-ca": "c"]), ["git", "ssh-ca"])
        Store.noteAnswer(relay.rk, at: now + 140)
        XCTAssertNil(record()?.fault)
        XCTAssertNotNil(record()?.sentKeys)
        Store.forget(relay)
        XCTAssertNil(record())
    }

    func testPairTroubles() {
        let end = ". Before you try again, look for a device that you did not pair. On the relay's machine, run: sudo agent-sign devices"
        func trouble(_ text: String, _ status: Int? = 409, unreachable: Bool = false, unsigned: Bool = false) -> PairTrouble {
            var e = RelayError(text + end, status: status)
            (e.unreachable, e.unsigned) = (unreachable, unsigned)
            return PairTrouble(e, relay: "vm")
        }
        XCTAssertEqual(trouble("device name iPhone is taken by another device. Unpair it first, or pair under another name"), .deviceTaken)
        XCTAssertEqual(trouble("bad pairing code", 401), .oldLink)
        XCTAssertEqual(trouble("the relay holds 4 devices already"), .full)
        XCTAssertEqual(trouble("key name mac-git is held by another device"), .keyHeld("mac-git"))
        XCTAssertEqual(trouble("cannot save the pairing", 500), .cannotSave)
        XCTAssertEqual(trouble("Cannot reach vm: x", nil, unreachable: true), .notReached)
        XCTAssertEqual(trouble("vm answered without a valid relay signature (HTTP 200)", 200, unsigned: true), .wrongRelay)
        XCTAssertEqual(trouble("source address not allowed", 403), .relay(.addressNotAllowed))
        XCTAssertEqual(PairTrouble(RelayError("vm did not confirm the keys that this device sent. Something"), relay: "vm"), .notConfirmed)
    }

    // MARK: Access, keys, name, target

    func testOpenAccessEnds() throws {
        func access(_ id: String, _ s: TimeInterval) -> OpenAccess { OpenAccess(id: id, relay: "vm", rk: "1", key: "ssh-ca", until: now + s) }
        try Store.addAccess(access("long", 900), now: now)
        try Store.addAccess(access("short", 60), now: now)
        XCTAssertEqual(Store.openAccess(now: now).map(\.id), ["short", "long"])
        XCTAssertEqual(Store.openAccess(now: now + 60).map(\.id), ["long"])
        try Store.addAccess(access("long", 100), now: now + 61)
        XCTAssertEqual(try JSONDecoder().decode([OpenAccess].self, from: XCTUnwrap(defaults.data(forKey: "openAccess"))), [access("long", 100)])
    }

    func testDeadKeys() throws {
        Biometry.read = { "a" }
        Store.noteKeyWorks("login")
        XCTAssertEqual(Store.deadKeys(["login", "git"]), [])
        Biometry.read = { nil }
        XCTAssertEqual(Store.deadKeys(["login", "git"]), [], "Face ID is locked now")
        Biometry.read = { "b" }
        XCTAssertEqual(Store.deadKeys(["login", "git"]), ["login"], "git has no record")
        Store.noteKeyWorks("login")
        XCTAssertEqual(Store.deadKeys(["login"]), [])
        Store.forgetKeyState("login")
        Biometry.read = { "c" }
        XCTAssertEqual(Store.deadKeys(["login"]), [])

        let s = DeskStore(dir: dir)
        let touch = DeskStore.DeskKey(name: "mac-git", line: "x", source: .enclave, protection: .touchID, biometry: "a")
        let password = DeskStore.DeskKey(name: "mac-login", line: "y", source: .enclave, protection: .password, biometry: "a")
        try s.saveKeys([touch, password])
        XCTAssertEqual(s.deadKeys(), ["mac-git"], "the login password still guards the other")
        s.noteKeyWorks(password)
        s.noteKeyWorks(touch)
        XCTAssertEqual(s.keys.map(\.biometry), ["c", "a"])
        XCTAssertEqual(s.deadKeys(), [])
    }

    func testTheDeviceName() throws {
        try Store.setDeviceName("  My iPhone \n")
        XCTAssertEqual(Store.deviceName, "My iPhone")
        let s = DeskStore(dir: dir)
        try s.setDevice("Mac mini")
        for bad in ["", "  ", "a\nb", "a\u{202e}b", String(repeating: "a", count: 65)] {
            XCTAssertThrowsError(try Store.setDeviceName(bad), bad)
            XCTAssertThrowsError(try s.setDevice(bad), bad)
        }
        XCTAssertEqual(Store.deviceName, "My iPhone")
        XCTAssertEqual(s.device, "Mac mini")
        XCTAssertEqual(DeviceName.unpairCommand("Ann's $(x)"), #"sudo agent-sign unpair 'Ann'\''s $(x)'"#)
    }

    func testTheTargetCountsOnce() {
        Store.setTarget(.trust, rid: "a", rk: "1", now: now)
        XCTAssertEqual(Store.takeTarget(rid: "a", rk: "1", now: now + 30), .trust)
        XCTAssertNil(Store.takeTarget(rid: "a", rk: "1", now: now + 30))
        for (rid, rk, after) in [("b", "1", 1.0), ("a", "2", 1), ("a", "1", 31), ("a", "1", -1)] {
            Store.setTarget(.unexpected, rid: "a", rk: "1", now: now)
            XCTAssertNil(Store.takeTarget(rid: rid, rk: rk, now: now + after))
            XCTAssertNil(Store.takeTarget(rid: "a", rk: "1", now: now), "a target that does not fit goes too")
        }
    }

    // MARK: Two processes

    /// The other process of the next test.
    func testAsTheExtension() throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["STORED_DATA_FOLDER"], let name = env["STORED_DATA_SUITE"] else { throw XCTSkip("not the other process") }
        let mine = Store.testDefaults
        (Store.testDefaults, Store.testFolder) = (UserDefaults(suiteName: name), URL(fileURLWithPath: folder))
        defer { (Store.testDefaults, Store.testFolder) = (mine, dir) }
        try change("extension")
    }

    private static let rounds = 60

    private func change(_ who: String) throws {
        for i in 0..<Self.rounds {
            try Store.trust("SHA256:\(who)-\(i)", as: "\(who)-\(i)", relay: "vm")
            try Store.addAccess(OpenAccess(id: "\(who)-\(i)", relay: "vm", rk: "1", key: "ssh-ca", until: Date().addingTimeInterval(3600)))
        }
    }

    func testTheAppAndTheExtensionKeepEachOthersChanges() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.arguments[0])
        p.arguments = ["-XCTest", "AgentSignCoreTests.StoredDataTests/testAsTheExtension", Bundle(for: Self.self).bundlePath]
        p.environment = ProcessInfo.processInfo.environment.merging(["STORED_DATA_FOLDER": dir.path, "STORED_DATA_SUITE": suite]) { $1 }
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        // Start together: wait for the first change of the other process.
        let end = Date().addingTimeInterval(30)
        while Store.hostPins.isEmpty, p.isRunning, Date() < end { usleep(1000) }
        let together = p.isRunning
        try change("app")
        p.waitForEnd()
        XCTAssertEqual(p.terminationStatus, 0)
        XCTAssertTrue(together, "the two did not run at the same time")
        XCTAssertEqual(Store.hostPins.count, 2 * Self.rounds)
        XCTAssertEqual(Store.hosts.info.count, 2 * Self.rounds)
        XCTAssertEqual(Store.openAccess().count, 2 * Self.rounds)
        XCTAssertEqual(Store.entries.count, 2 * Self.rounds)
    }

    func testThreadsKeepEachOthersChanges() throws {
        let f = HistoryFile(dir.appendingPathComponent("history.json")), s = DeskStore(dir: dir)
        DispatchQueue.concurrentPerform(iterations: 40) { i in
            try? f.add([line(i)])
            try? s.updateData { $0.access.append(OpenAccess(id: "\(i)", relay: "vm", rk: "1", key: "k", until: now)) }
        }
        XCTAssertEqual(f.entries().count, 40)
        XCTAssertEqual(s.data.access.count, 40)
    }

    func testTheLastUpdate() {
        let first = UpdateDone.next(after: nil, commit: "a", versions: ["vm": "1", "desk": "1"], now: now)
        XCTAssertNil(first.at, "nobody saw that update")
        let second = UpdateDone.next(after: first, commit: "b", versions: ["vm": "2", "desk": "1", "new": "2"], now: now)
        XCTAssertEqual([second.changed], [1], "a new part is no change")
        XCTAssertEqual(second.at, now)
        XCTAssertEqual(UpdateDone.next(after: second, commit: "b", versions: second.versions, now: now + 9), second)
        XCTAssertEqual(UpdateDone.next(after: second, commit: "c", versions: second.versions, now: now + 9).at, now, "that release changed no part")
    }
}

/// What the desk keeps while it works.
final class DeskMemoryTests: XCTestCase {
    private let q = DeskQueueTests()

    override func setUpWithError() throws { try q.setUpWithError() }
    override func tearDown() { q.tearDown() }

    private func requests() -> [HistoryEntry.Request] {
        q.store.history.entries().compactMap { if case .request(let r) = $0.content { return r } else { return nil } }
    }

    func testEachRequestLeavesOneEntry() async throws {
        let h = try q.relay("vm")
        q.add("a", to: h)
        _ = await q.desk().pollOnce()
        var r = try XCTUnwrap(requests().first)
        XCTAssertEqual(r.result, .approved)
        XCTAssertEqual([r.relay, r.key, r.id], ["vm", "mac-git", rid("a")])
        XCTAssertNil(r.granted)

        q.owner.onStuck = { _ in .denied }
        q.add("b", to: h, broken: true)
        _ = await q.desk().pollOnce()
        r = try XCTUnwrap(requests().first)
        XCTAssertEqual(r.result, .refused)
        XCTAssertNotNil(r.reason)

        // The signature went out, and no reply came: never "expired".
        FakeRelays.locked { h.script = { c in c.path.hasSuffix("/answer") ? .proxy(502) : nil } }
        q.add("c", to: h, seconds: 3)
        _ = await q.desk().pollOnce()
        XCTAssertEqual(requests().first?.result, .notConfirmed)
        FakeRelays.locked { (h.script, h.requests) = (nil, [:]) }

        // Another device was faster.
        FakeRelays.locked {
            h.script = { c in
                guard c.path.hasSuffix("/answer") else { return nil }
                var now = h.requests[rid("d")]!
                (now.state, now.result) = ("failed", "approved on iphone")
                return .json(409, try! JSONEncoder().encode(now))
            }
        }
        q.add("d", to: h)
        _ = await q.desk().pollOnce()
        XCTAssertEqual(requests().first?.result, .approvedOn("iphone"))
        XCTAssertEqual(requests().count, 4)
    }

    func testAMissingYubiKeyIsSaid() async throws {
        let h = try q.relay("vm")
        try q.store.saveKeys(q.store.keys.map { .init(name: "yk-git", line: $0.line) })
        q.add("a", to: h, key: "yk-git")
        q.add("b", to: h, key: "yk-git", others: ["iphone"])
        // An agent that answers, and has no key.
        let sock = q.dir.path + "/empty.sock"
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-agent")
        agent.arguments = ["-D", "-a", sock]
        agent.standardOutput = FileHandle.nullDevice
        try agent.run()
        defer { agent.stop() }
        try await q.wait("the agent") { FileManager.default.fileExists(atPath: sock) }
        let from = q.desk()
        let d = DeskSigner(store: q.store, agent: AgentClient(socketPath: sock), approver: q.owner, transport: from.transport, session: from.session)
        (d.presenceProbe, d.unlockedProbe, d.yubiKeyPlugged, d.pinTries) = ({ true }, { true }, { false }, YubiKeyPINTries())
        (d.askEvery, d.askAtMost) = (0.02, 0.1)
        q.owner.onStuck = { _ in .timedOut }
        _ = await d.pollOnce()
        XCTAssertEqual(q.owner.phases, [.noYubiKey(key: "yk-git")], "the other devices have the second one")
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: requests().map { ($0.id, $0.result) }), [rid("a"): .noYubiKey, rid("b"): .leftTo("iphone")])
    }

    func testARelayIsRemembered() async throws {
        let h = try q.relay("vm"), rk = q.store.relays[0].rk
        _ = await q.desk().pollOnce()
        let first = try XCTUnwrap(q.store.data.relays[rk])
        XCTAssertNotNil(first.lastAnswer)
        XCTAssertNil(first.fault)
        FakeRelays.locked { h.script = { _ in .json(401, Data(#"{"error":"unauthorized"}"#.utf8)) } }
        _ = await q.desk().pollOnce()
        XCTAssertEqual(q.store.data.relays[rk]?.fault?.trouble(relay: "vm"), .unpaired)
        FakeRelays.locked { h.script = { _ in .lost(0.01) } }
        _ = await q.desk().pollOnce()
        XCTAssertEqual(q.store.data.relays[rk]?.fault?.trouble(relay: "vm"), .notReached)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(q.store.data.relays[rk]?.lastAnswer), try XCTUnwrap(first.lastAnswer))
    }

    /// A poll writes nothing while the relay answers.
    func testAPollDoesNotWriteEachTime() async throws {
        try q.relay("vm")
        let d = q.desk(), file = q.dir.appendingPathComponent("desk-state.json").path
        _ = await d.pollOnce()
        let before = try FileManager.default.attributesOfItem(atPath: file)[.modificationDate] as? Date
        for _ in 0..<3 { _ = await d.pollOnce() }
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file)[.modificationDate] as? Date, before)
    }

    private func manager() -> DeskKeyManager {
        let d = q.desk()
        return DeskKeyManager(store: q.store, agentSocket: "", transport: { d.transport }, session: d.session)
    }

    func testRemoveARelay() async throws {
        let h = try q.relay("vm")
        try q.relay("b")
        try q.store.updateRelays { $0.map { r in var r = r; r.device = "mac-desk"; return r } }
        _ = await q.desk().pollOnce()
        let m = manager(), relays = q.store.relays
        let old = DeskKeyManager.removeTimeout
        DeskKeyManager.removeTimeout = 0.3
        defer { DeskKeyManager.removeTimeout = old }
        // It does not answer.
        FakeRelays.locked { h.script = { c in c.method == "DELETE" ? .lost(20) : nil } }
        let start = Date()
        var r = try await m.remove(relays[0])
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertTrue(r.staysThere)
        XCTAssertEqual(r.command, "sudo agent-sign unpair 'mac-desk'")
        r = try await m.remove(relays[1])
        XCTAssertFalse(r.staysThere)
        XCTAssertNil(r.problem)
        XCTAssertEqual(q.store.relays, [])
        XCTAssertEqual(q.store.data.relays, [:])
        XCTAssertEqual(q.store.history.entries().map(\.content), [.event(.removedRelay, "b"), .event(.removedRelay, "vm")])
    }

    func testSendTheKeysToOneRelay() async throws {
        let a = try q.relay("a"), b = try q.relay("b")
        let rk = q.store.relays[0].rk
        let r = await manager().sync(rk: rk)
        XCTAssertEqual(r.synced, ["a"])
        XCTAssertEqual(q.calls(a, "/v1/keys").count, 1)
        XCTAssertEqual(q.calls(b, "/v1/keys").count, 0)
        XCTAssertEqual(q.store.data.relays[rk]?.unsentKeys(["mac-git": q.store.keys[0].line, "mac-login": "x"]), ["mac-login"])
        let none = await manager().sync(rk: "none")
        XCTAssertEqual(none, DeskKeyManager.SyncReport())
    }

    func testPairWithNoCommandLine() async throws {
        let h = FakeRelays.Host(), rk = Relay.rk(for: h.key.publicKey.rawRepresentation)
        FakeRelays.locked { FakeRelays.hosts["vm.test"] = h }
        func link(_ name: String = "vm") throws -> PairingLink {
            try PairingLink("agentsign://pair?v=1&name=\(name)&url=https://vm.test&key=\(h.key.publicKey.rawRepresentation.base64URL)&code=\(Data(repeating: 2, count: 16).base64URL)")
        }
        func trouble(_ l: PairingLink, _ device: String) async -> PairTrouble? {
            do { _ = try await manager().pair(l, device: device, enclave: false, yubikey: false); return nil } catch { return (error as? PairError)?.trouble }
        }
        var t = await trouble(try link(), " ")
        XCTAssertEqual(t, .badDeviceName)
        XCTAssertEqual(FakeRelays.locked { h.calls.count }, 0)
        FakeRelays.locked { h.script = { _ in .json(401, Data(#"{"error":"bad pairing code"}"#.utf8)) } }
        t = await trouble(try link(), "mac")
        XCTAssertEqual(t, .oldLink)
        XCTAssertEqual(q.store.relays, [])
        XCTAssertEqual(q.store.history.entries(), [])

        FakeRelays.locked {
            h.script = { c in
                guard c.path == "/v1/pair" else { return nil }
                return .json(200, Data(#"{"relay":"vm","rk":"\#(rk)","body_sha256":"\#(Data(SHA256.hash(data: c.body)).hex)"}"#.utf8))
            }
        }
        let p = try await manager().pair(try link(), device: "Mac mini", enclave: false, yubikey: false)
        XCTAssertEqual(p.relay.device, "Mac mini")
        XCTAssertEqual(q.store.relays, [p.relay])
        XCTAssertEqual(q.store.device, "Mac mini")
        XCTAssertEqual(q.store.data.relays[rk]?.unsentKeys(["mac-git": q.store.keys[0].line]), [])
        XCTAssertEqual(q.store.history.entries().map(\.content), [.event(.paired, "vm")])
        let sent = await manager().syncAfter(p)
        XCTAssertNil(sent)

        // Another relay with this name.
        let other = FakeRelays.Host()
        let l = try PairingLink("agentsign://pair?v=1&name=vm&url=https://vm.test&key=\(other.key.publicKey.rawRepresentation.base64URL)&code=\(Data(repeating: 2, count: 16).base64URL)")
        t = await trouble(l, "mac")
        XCTAssertEqual(t, .nameTaken(relay: "vm", rk: rk))
    }

    /// The access lasts as long as the certificate, and is there only after the relay said yes.
    func testApprovedAccessIsKept() async throws {
        let h = try q.relay("vm")
        try q.store.saveKeys(q.store.keys.map { .init(name: "mac-ssh-ca", line: $0.line, source: .enclave) })
        func add(_ id: String) {
            q.add(id, to: h, key: "mac-ssh-ca")
            let user = SSHSignature.p256PublicKeyBlob(x963: P256.Signing.PrivateKey().publicKey.x963Representation)
            FakeRelays.locked {
                h.requests[rid(id)]?.relay = "vm"
                h.requests[rid(id)]?.data = user.base64EncodedString()
                h.requests[rid(id)]?.payload = nil
            }
        }
        q.owner.onAsk = { _ in .denied }
        add("no")
        _ = await q.desk().pollOnce()
        XCTAssertEqual(q.store.data.access, [])
        q.owner.onAsk = { _ in .approved }
        add("yes")
        let start = Date()
        _ = await q.desk().pollOnce()
        let r = try XCTUnwrap(requests().first), a = try XCTUnwrap(q.store.data.access.first)
        XCTAssertEqual(r.result, .approved)
        let seconds = try XCTUnwrap(r.granted)
        XCTAssertEqual(seconds, SSHCertCheck(keyName: "mac-ssh-ca").durations.first)
        XCTAssertEqual([a.id, a.relay, a.rk, a.key], [rid("yes"), "vm", q.store.relays[0].rk, "mac-ssh-ca"])
        XCTAssertEqual(a.until.timeIntervalSince(start), TimeInterval(seconds), accuracy: 5)
    }

    /// A host that names its key once is remembered, on the pin that the owner made on the card.
    func testAHostThatNamesItsKeyIsRemembered() async throws {
        let h = try q.relay("vm"), host = P256.Signing.PrivateKey(), session = Data(repeating: 7, count: 32)
        try q.store.saveKeys(q.store.keys.map { .init(name: "mac-login", line: $0.line, source: .enclave) })
        let mine = q.store.keys[0].blob, hostBlob = SSHSignature.p256PublicKeyBlob(x963: host.publicKey.x963Representation)
        let fp = try SSHPublicKey(blob: hostBlob).fingerprint
        let sig = SSHSignature.ecdsaP256Blob(raw: try host.signature(for: session).rawRepresentation)
        func add(_ id: String, named: Bool) {
            var w = SSHWriter()
            w.string(session); w.byte(50); w.string("root"); w.string("ssh-connection")
            w.string(named ? "publickey-hostbound-v00@openssh.com" : "publickey")
            w.byte(1); w.string("ecdsa-sha2-nistp256"); w.string(mine)
            if named { w.string(hostBlob) }
            q.add(id, to: h, key: "mac-login")
            FakeRelays.locked {
                h.requests[rid(id)]?.data = w.data.base64EncodedString()
                h.requests[rid(id)]?.payload = nil
                h.requests[rid(id)]?.binds = [.init(hostKey: hostBlob.base64EncodedString(), sessionID: session.base64EncodedString(),
                                                   signature: sig.base64EncodedString(), forwarding: false)]
            }
        }
        add("plain", named: false)
        q.owner.onAsk = { [q] _ in q.owner.trustNow("server"); return .approved }
        _ = await q.desk().pollOnce()
        XCTAssertEqual(q.store.pins, [fp: "server"])
        XCTAssertEqual(q.store.hosts.info[fp]?.relay, "vm")
        XCTAssertNil(q.store.hosts.info[fp]?.namedHostKey)
        XCTAssertNil(requests().first?.unknownHostKey, "the owner trusted it before the approval")
        q.owner.onAsk = { _ in .denied }
        add("denied", named: true)
        _ = await q.desk().pollOnce()
        XCTAssertNil(q.store.hosts.info[fp]?.namedHostKey, "only an approved login counts")
        q.owner.onAsk = { _ in .approved }
        add("named", named: true)
        _ = await q.desk().pollOnce()
        XCTAssertEqual(q.store.hosts.info[fp]?.namedHostKey, true)
        XCTAssertNotNil(q.store.hosts.info[fp]?.trusted, "the date stays")
        add("later", named: false)
        _ = await q.desk().pollOnce()
        guard case .login(let f)? = q.owner.cards.last?.facts else { return XCTFail("no login") }
        XCTAssertEqual(f.pin?.namedHostKey, true)
        XCTAssertFalse(f.namesHostKey)
    }
}
#endif
