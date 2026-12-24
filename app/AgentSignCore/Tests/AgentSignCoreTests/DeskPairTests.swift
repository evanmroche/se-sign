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
    func pair() throws -> (Int32, String) {
        var c = URLComponents()
        c.scheme = "agentsign"
        c.host = "pair"
        c.queryItems = [.init(name: "v", value: "1"), .init(name: "name", value: "vm"), .init(name: "url", value: "https://127.0.0.1:9"),
                        .init(name: "key", value: fake.relay.key), .init(name: "code", value: Data(repeating: 2, count: 16).base64URL),
                        .init(name: "local", value: fake.url.absoluteString)]
        let p = Process()
        p.executableURL = try desk()
        p.arguments = ["pair", c.string!, "--device", "mac-desk", "--no-enclave", "--no-yubikey"]
        p.environment = ProcessInfo.processInfo.environment.merging(["AGENT_SIGN_DESK_HOME": dir.path, "AGENT_SIGN_DESK_SOFTWARE_TRANSPORT": "1",
                                                                     "AGENT_SIGN_DESK_AGENT": dir.path + "/none"]) { $1 }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, text)
    }

    func testPairingIsStored() throws {
        let (status, text) = try pair()
        XCTAssertEqual(status, 0, text)
        XCTAssertEqual(DeskStore(dir: dir).relays.map(\.rk), [fake.relay.rk])
        // The desk's own version goes out with its signed calls.
        XCTAssertTrue(fake.calls.contains { $0.version == "0.0.0+dev" }, text)
    }

    func testPairingWithSwappedKeysKeepsNothing() throws {
        let evil = P256.Signing.PrivateKey().publicKey.x963Representation
        fake.proxy = { body in
            guard var b = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], b["transport_key"] != nil else { return body }
            b["transport_key"] = evil.base64EncodedString()
            return try! JSONSerialization.data(withJSONObject: b)
        }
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
