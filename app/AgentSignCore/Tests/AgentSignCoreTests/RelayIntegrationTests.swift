#if !os(iOS)
import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// End to end against the real Go relay, with software keys in place of the phone:
/// pair, `ssh-keygen -Y sign` through `agent-sign-git`, review, approve, then verify the
/// signature with `ssh-keygen -Y verify`. It runs only when AGENT_SIGN_RELAY_BIN and
/// AGENT_SIGN_GIT_BIN name the built binaries (see app/README.md).
final class RelayIntegrationTests: XCTestCase {
    struct SoftSigner: TransportSigner {
        let key = P256.Signing.PrivateKey()
        var publicPoint: Data? { key.publicKey.x963Representation }
        func sign(_ data: Data) throws -> Data { try key.signature(for: data).derRepresentation }
    }

    var relayBin = ""
    var gitBin = ""
    var dir = URL(fileURLWithPath: "/tmp")
    var daemon: Process?

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let r = env["AGENT_SIGN_RELAY_BIN"], let g = env["AGENT_SIGN_GIT_BIN"] else {
            throw XCTSkip("AGENT_SIGN_RELAY_BIN and AGENT_SIGN_GIT_BIN are not set")
        }
        relayBin = r
        gitBin = g
        // A short path: macOS limits Unix socket paths to 104 bytes.
        dir = URL(fileURLWithPath: "/tmp/ssit-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("state"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("run"), withIntermediateDirectories: true)
    }

    override func tearDown() {
        daemon?.terminate()
        daemon?.waitUntilExit()
        try? FileManager.default.removeItem(at: dir)
    }

    @discardableResult
    func run(_ bin: String, _ args: [String], env: [String: String] = [:], wait: Bool = true) throws -> (Process, Pipe) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        if wait { p.waitUntilExit() }
        return (p, out)
    }

    func line(for key: P256.Signing.PrivateKey, _ comment: String) throws -> String {
        try SSHPublicKey(blob: SSHSignature.p256PublicKeyBlob(x963: key.publicKey.x963Representation)).line(comment: comment)
    }

    /// The desk's offline fallback against the real relay: the main URL cannot be reached, so
    /// pairing and polling go through the `local=` address from the pairing link.
    func testLocalFallbackEndToEnd() async throws {
        RelayClient.resetRoutes()
        let port = Int.random(in: 20000..<40000)
        let local = "http://127.0.0.1:\(port)"
        // Port 9 on loopback: nothing listens there, like a ts.net name that does not answer.
        let dead = "http://127.0.0.1:9"
        let config = """
        {"name":"mac-test","url":"https://mac.example.ts.net:8443","local_url":"\(local)","listen":"127.0.0.1:\(port)",
         "allow_from":["127.0.0.1","::1"],"ntfy_url":"","timeout_seconds":30,"rate":{"max":20,"window_seconds":600}}
        """
        let cfg = dir.appendingPathComponent("config.json")
        try config.write(to: cfg, atomically: true, encoding: .utf8)
        let run = dir.appendingPathComponent("run").path
        daemon = try self.run(relayBin, ["serve", "-config", cfg.path, "-state", dir.appendingPathComponent("state").path,
                                         "-run", run], wait: false).0
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: run + "/control.sock") {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let (_, out) = try self.run(relayBin, ["pair", "-run", run])
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let link = try PairingLink(try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix("agentsign://") }.map(String.init)))
        XCTAssertEqual(link.local?.absoluteString, local)
        var relay = link.relay
        relay.url = URL(string: dead)!
        relay.localURL = link.local
        let desk = SoftSigner()
        // Before the code goes to the local URL, the relay proves its key there.
        var only = relay
        only.url = try XCTUnwrap(link.local)
        only.localURL = nil
        let proven = await RelayClient(relay: only, signer: desk).provesKey()
        XCTAssertTrue(proven)
        let unproven = await RelayClient(relay: relay, signer: desk).provesKey()
        XCTAssertFalse(unproven)
        let res = try await RelayClient(relay: only, signer: desk).pair(code: link.code, device: "mac-desk", apnsToken: "", apnsEnv: "development",
                                        keys: ["git": try line(for: P256.Signing.PrivateKey(), "mac-git")],
                                        transportKey: desk.publicPoint!)
        XCTAssertEqual(res.rk, relay.rk)
        let client = RelayClient(relay: relay, signer: desk, useLocal: true)
        let pending = try await client.pending()
        XCTAssertEqual(RelayClient.lastRoute(relay.rk), .local)
        XCTAssertTrue(pending.isEmpty)
        // Without the fallback, the same relay cannot be reached.
        do {
            _ = try await RelayClient(relay: relay, signer: desk).pending()
            XCTFail("reached the relay through a dead URL")
        } catch let e as RelayError {
            XCTAssertNil(e.status, e.description)
            XCTAssertTrue(e.unreachable)
        }
    }

    func testGitSignatureEndToEnd() async throws {
        let port = Int.random(in: 20000..<40000)
        let base = "http://127.0.0.1:\(port)"
        let config = """
        {"name":"mac-test","url":"\(base)","listen":"127.0.0.1:\(port)","allow_from":[],"ntfy_url":"",
         "timeout_seconds":30,"rate":{"max":20,"window_seconds":600}}
        """
        let cfg = dir.appendingPathComponent("config.json")
        try config.write(to: cfg, atomically: true, encoding: .utf8)
        let run = dir.appendingPathComponent("run").path
        daemon = try self.run(relayBin, ["serve", "-config", cfg.path, "-state", dir.appendingPathComponent("state").path,
                                         "-run", run], wait: false).0
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: run + "/control.sock") {
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        // Pairing: the link carries the relay key and the one-time code.
        let (_, out) = try self.run(relayBin, ["pair", "-run", run])
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let link = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix("agentsign://") }.map(String.init))
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(string: link)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let relay = Relay(name: "mac-test", url: URL(string: base)!, key: try XCTUnwrap(q["key"]))
        let phone = SoftSigner()
        let login = P256.Signing.PrivateKey(), git = P256.Signing.PrivateKey()
        let client = RelayClient(relay: relay, signer: phone)
        let res = try await client.pair(code: try XCTUnwrap(q["code"]), device: "test", apnsToken: "", apnsEnv: "development",
                                        keys: ["login": try line(for: login, "iphone-agent-sign-login"),
                                               "git": try line(for: git, "iphone-agent-sign-git")],
                                        transportKey: phone.publicPoint!)
        XCTAssertEqual(res.rk, relay.rk)

        // The relay takes the version in the signature, and says it back.
        let status = try await client.status()
        XCTAssertEqual(status.protocolNumber, RelayClient.protocolNumber)
        XCTAssertEqual(status.devices.map(\.device), ["test"])
        XCTAssertEqual(status.devices.first?.version, RelayClient.appVersion)
        // This relay sends no banners. It still takes the build of the app.
        try await client.sendToken("", env: "development", app: AppBuild(channel: "xcode", build: "1234.0", ends: 1_800_000_000))
        // A refused call names the protocol, so an older app can ask for its update.
        let (refused, _) = try await URLSession.shared.data(from: relay.url.appendingPathComponent("v1/status"))
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: refused) as? [String: Any])
        XCTAssertEqual(body["error"] as? String, "unauthorized")
        XCTAssertEqual(body["protocol"] as? Int, RelayClient.protocolNumber)

        // git runs the wrapper like this. The wrapper sends the payload, then runs ssh-keygen.
        let commit = """
        tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904
        author Test <t@example.com> 1797465600 +0000
        committer Test <t@example.com> 1797465600 +0000

        End to end test commit

        """
        let payload = dir.appendingPathComponent("payload")
        try commit.write(to: payload, atomically: true, encoding: .utf8)
        let pub = dir.appendingPathComponent("git.pub")
        try (try line(for: git, "iphone-agent-sign-git") + "\n").write(to: pub, atomically: true, encoding: .utf8)
        let (signer, signerOut) = try self.run(gitBin, ["-Y", "sign", "-n", "git", "-f", pub.path, "-U", payload.path],
                                                env: ["SSH_AUTH_SOCK": run + "/agent.sock"], wait: false)

        // The phone side: find the request, check it, approve it.
        var pending: [SignRequest] = []
        for _ in 0..<50 {
            pending = try await client.pending()
            if !pending.isEmpty { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let req = try XCTUnwrap(pending.first)
        XCTAssertEqual(req.key, "git")
        let signed = try await client.fetch(req.id)
        XCTAssertTrue(signed.verify(with: relay))
        let review = Checks.review(try signed.request(), relay: relay,
                                   context: CheckContext(keyBlobs: ["login": SSHSignature.p256PublicKeyBlob(x963: login.publicKey.x963Representation),
                                                                    "git": SSHSignature.p256PublicKeyBlob(x963: git.publicKey.x963Representation)],
                                                         hostPins: [:]))
        XCTAssertEqual(review.status, .approvable)
        XCTAssertEqual(review.title, "End to end test commit")
        let data = try XCTUnwrap(Data(base64Encoded: req.data))
        let blob = SSHSignature.ecdsaP256Blob(raw: try git.signature(for: data).rawRepresentation)
        let after = try await client.answer(req.id, approve: true, signature: blob)
        XCTAssertEqual(after.state, "approved")

        signer.waitUntilExit()
        let sOut = String(data: signerOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(signer.terminationStatus, 0, sOut)

        // ssh-keygen must accept the signature it got through the relay.
        let allowed = dir.appendingPathComponent("allowed")
        try ("test@example.com namespaces=\"git\" " + (try line(for: git, "x")) + "\n").write(to: allowed, atomically: true, encoding: .utf8)
        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        verify.arguments = ["-Y", "verify", "-f", allowed.path, "-I", "test@example.com", "-n", "git", "-s", payload.path + ".sig"]
        verify.standardInput = try FileHandle(forReadingFrom: payload)
        let vOut = Pipe()
        verify.standardOutput = vOut
        verify.standardError = vOut
        try verify.run()
        verify.waitUntilExit()
        XCTAssertEqual(verify.terminationStatus, 0, String(data: vOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")

        // A replayed answer is refused: the request is no longer pending.
        do {
            _ = try await client.answer(req.id, approve: true, signature: blob)
            XCTFail("a second answer was accepted")
        } catch let e as RelayError {
            XCTAssertEqual(e.status, 409)
        }
    }

    /// Method ssh-ca end to end: `agent-sign cert` asks, the phone side builds the certificate in
    /// Swift, the Go relay verifies it, and the client writes a file that ssh-keygen reads.
    func testCertificateEndToEnd() async throws {
        let port = Int.random(in: 40000..<50000)
        let base = "http://127.0.0.1:\(port)"
        let cfg = dir.appendingPathComponent("config.json")
        try """
        {"name":"mac-test","url":"\(base)","listen":"127.0.0.1:\(port)","allow_from":[],"ntfy_url":"",
         "timeout_seconds":30,"rate":{"max":20,"window_seconds":600}}
        """.write(to: cfg, atomically: true, encoding: .utf8)
        let run = dir.appendingPathComponent("run").path
        daemon = try self.run(relayBin, ["serve", "-config", cfg.path, "-state", dir.appendingPathComponent("state").path,
                                         "-run", run], wait: false).0
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: run + "/control.sock") {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let (_, out) = try self.run(relayBin, ["pair", "-run", run])
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let link = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix("agentsign://") }.map(String.init))
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(string: link)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let relay = Relay(name: "mac-test", url: URL(string: base)!, key: try XCTUnwrap(q["key"]))
        let phone = SoftSigner()
        let ca = P256.Signing.PrivateKey()
        let caBlob = SSHSignature.p256PublicKeyBlob(x963: ca.publicKey.x963Representation)
        let client = RelayClient(relay: relay, signer: phone)
        _ = try await client.pair(code: try XCTUnwrap(q["code"]), device: "test", apnsToken: "", apnsEnv: "development",
                                  keys: ["login": try line(for: P256.Signing.PrivateKey(), "l"),
                                         "ssh-ca": try line(for: ca, "iphone-agent-sign-ca")],
                                  transportKey: phone.publicPoint!)

        // The client side, as an unlock script runs it: an ephemeral key, then agent-sign cert.
        let key = dir.appendingPathComponent("key")
        try self.run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "unlock", "-f", key.path])
        let certFile = dir.appendingPathComponent("key-cert.pub")
        let (asker, askerOut) = try self.run(relayBin, ["cert", "-key", "ssh-ca", "-in", key.path + ".pub", "-out", certFile.path,
                                                         "-sock", run + "/agent.sock"], wait: false)

        var pending: [SignRequest] = []
        for _ in 0..<50 {
            pending = try await client.pending()
            if !pending.isEmpty { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let req = try XCTUnwrap(pending.first)
        let review = Checks.review(req, relay: relay, context: CheckContext(keyBlobs: ["ssh-ca": caBlob], hostPins: [:]))
        XCTAssertEqual(review.status, .approvable)
        let data = try XCTUnwrap(Data(base64Encoded: req.data))
        let now = UInt64(Date().timeIntervalSince1970)
        let fields = SSHCertificate.Fields(subject: data, caKey: caBlob, serial: 7, keyID: "agent-sign mac-test req=\(req.id) until=\(now + 900)",
                                           principal: SSHCertificate.principal(relay: relay.name), validAfter: now - 60, validBefore: now + 900)
        let cert = try SSHCertificate.build(fields) { SSHSignature.ecdsaP256Blob(raw: try ca.signature(for: $0).rawRepresentation) }
        let after = try await client.answer(req.id, approve: true, signature: cert)
        XCTAssertEqual(after.state, "approved")

        asker.waitUntilExit()
        let aOut = String(data: askerOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(asker.terminationStatus, 0, aOut)
        let (lister, listOut) = try self.run("/usr/bin/ssh-keygen", ["-L", "-f", certFile.path])
        let listed = String(data: listOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(lister.terminationStatus, 0, listed)
        XCTAssertTrue(listed.contains("agent-sign-mac-test"), listed)
        XCTAssertTrue(listed.contains("until=\(now + 900)"), listed)
    }
}
#endif
