#if os(macOS)
import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// `agent-sign-desk pair` as a process: what it keeps when the relay took other keys.
final class DeskPairTests: XCTestCase {
    var dir = URL(fileURLWithPath: "/tmp")
    var fake: FakeRelay!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("asdp-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fake = try FakeRelay(device: nil)
        // One key, so the pairing needs no YubiKey and no Secure Enclave.
        let line = try SSHPublicKey(blob: SSHSignature.p256PublicKeyBlob(x963: P256.Signing.PrivateKey().publicKey.x963Representation)).line(comment: "k")
        try DeskStore(dir: dir).saveKeys([.init(name: "yk-git", line: line, source: .agent)])
    }

    override func tearDown() {
        fake.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    /// The built desk, next to the test bundle.
    func desk() throws -> URL {
        let here = Bundle(for: Self.self).bundleURL
        let bin = [here, here.deletingLastPathComponent()].map { $0.appendingPathComponent("agent-sign-desk") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        return try XCTUnwrap(bin, "no agent-sign-desk next to \(here.path)")
    }

    /// Pairs through the local URL: a link's main URL must be https, and nothing listens there.
    func pair(enclave: Bool = false, exe: URL? = nil) throws -> (Int32, String) {
        var c = URLComponents()
        c.scheme = "agentsign"
        c.host = "pair"
        c.queryItems = [.init(name: "v", value: "1"), .init(name: "name", value: "vm"), .init(name: "url", value: "https://127.0.0.1:9"),
                        .init(name: "key", value: fake.relay.key), .init(name: "code", value: Data(repeating: 2, count: 16).base64URL),
                        .init(name: "local", value: fake.url.absoluteString)]
        let p = Process()
        p.executableURL = try exe ?? desk()
        p.arguments = ["pair", c.string!, "--device", "mac-desk", "--no-yubikey"] + [enclave ? "--allow-password" : "--no-enclave"]
        p.environment = ProcessInfo.processInfo.environment.merging(["AGENT_SIGN_DESK_HOME": dir.path, "AGENT_SIGN_DESK_SOFTWARE_TRANSPORT": "1",
                                                                     "AGENT_SIGN_DESK_AGENT": dir.path + "/none"]) { $1 }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitForEnd()
        return (p.terminationStatus, text)
    }

    func testPairingIsStored() throws {
        let (status, text) = try pair()
        XCTAssertEqual(status, 0, text)
        XCTAssertEqual(DeskStore(dir: dir).relays.map(\.rk), [fake.relay.rk])
        // The desk's own version goes out with its signed calls.
        XCTAssertTrue(fake.calls.contains { $0.version == "0.0.0+dev" }, text)
    }

    /// The installed command is a link to the binary in the app. It sends the version of the app.
    func testLinkedCommandSendsTheVersionOfTheApp() throws {
        let fm = FileManager.default
        let contents = dir.appendingPathComponent("Desk.app/Contents"), exe = contents.appendingPathComponent("MacOS/agent-sign-desk")
        try fm.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: desk(), to: exe)
        let info = ["CFBundleShortVersionString": "1.4.0", "AgentSignCommit": FakeRelay.commit, "CFBundleExecutable": "agent-sign-desk"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        let link = dir.appendingPathComponent("agent-sign-desk")
        try fm.createSymbolicLink(at: link, withDestinationURL: exe)
        XCTAssertEqual(ReleaseVersion.info(ofExecutable: link)?["AgentSignCommit"] as? String, FakeRelay.commit)
        XCTAssertNil(ReleaseVersion.info(ofExecutable: dir.appendingPathComponent("none/bin/agent-sign-desk")))
        let (status, text) = try pair(exe: link)
        XCTAssertEqual(status, 0, text)
        XCTAssertEqual(Set(fake.calls.compactMap(\.version)), ["1.4.0+\(FakeRelay.commit)"], text)
    }

    /// A relay with a newer protocol took the pairing, so the desk keeps it and its keys.
    func testPairingWithANewerRelayIsStored() throws {
        let rk = fake.relay.rk
        fake.handler = { c in
            guard c.path == "/v1/pair" else { return c.path == "/v1/requests" ? .json(200, #"{"requests":[]}"#) : nil }
            return .json(200, #"{"relay":"vm","rk":"\#(rk)","body_sha256":"\#(Data(SHA256.hash(data: c.body)).hex)","protocol":2}"#)
        }
        let (status, text) = try pair()
        XCTAssertEqual(status, 0, text)
        XCTAssertTrue(text.contains("vm is newer than this app. Update Agent Sign on this device"), text)
        XCTAssertEqual(DeskStore(dir: dir).relays.map(\.rk), [rk])
    }

    /// A proxy that puts its own transport key in the pairing. Returns that key.
    func swapKeys() -> Data {
        let evil = P256.Signing.PrivateKey().publicKey.x963Representation
        fake.proxy = { body in
            guard var b = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], b["transport_key"] != nil else { return body }
            b["transport_key"] = evil.base64EncodedString()
            return try! JSONSerialization.data(withJSONObject: b)
        }
        return evil
    }

    /// The Mac keys that the refused run made go away. A key file from before the run stays.
    func testPairingWithSwappedKeysDestroysOnlyItsNewKeys() throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("no Secure Enclave") }
        try DeskTests().skipIfScreenLocked()
        let store = DeskStore(dir: dir)
        let old = try store.makeEnclaveKey("mac-git", userCheck: false)
        try store.saveKeys(store.keys + [old])
        let blob = try Data(contentsOf: store.enclaveURL("mac-git"))
        let evil = swapKeys()
        let (status, text) = try pair(enclave: true)
        XCTAssertEqual(fake.pairedKey, evil)
        XCTAssertEqual(status, 1, text)
        // A Mac that cannot ask for its owner makes no key. Then this run has nothing to destroy.
        guard !text.contains("key mac-login: not made") else { throw XCTSkip("this Mac cannot make a key: \(text)") }
        XCTAssertTrue(text.contains("key mac-login: deleted again"), text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.enclaveURL("mac-login").path))
        XCTAssertEqual(try Data(contentsOf: store.enclaveURL("mac-git")), blob)
        XCTAssertEqual(store.keys.map(\.name), ["yk-git", "mac-git"])
        XCTAssertEqual(store.relays, [])
    }

    func testPairingWithSwappedKeysKeepsNothing() throws {
        let evil = swapKeys()
        let keys = try Data(contentsOf: dir.appendingPathComponent("keys.json"))
        let (status, text) = try pair()
        XCTAssertEqual(fake.pairedKey, evil)
        XCTAssertEqual(status, 1, text)
        XCTAssertTrue(text.contains("run: sudo agent-sign unpair."), text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("relays.json").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("device").path))
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("keys.json")), keys)
    }
}
#endif
