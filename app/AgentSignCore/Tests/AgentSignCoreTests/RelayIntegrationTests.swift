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
        daemon?.stop()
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
        if wait { p.waitForEnd() }
        return (p, out)
    }

    func line(for key: P256.Signing.PrivateKey, _ comment: String) throws -> String {
        try SSHPublicKey(blob: SSHSignature.p256PublicKeyBlob(x963: key.publicKey.x963Representation)).line(comment: comment)
    }

    /// The desk's offline fallback against the real relay: the main URL cannot be reached, so
    /// pairing and polling go through the `local=` address from the pairing link.
    func testLocalFallbackEndToEnd() async throws {
        RelayClient.resetRoutes()
        let port = try freePort()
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

    /// A relay with one paired phone.
    private struct Paired {
        let relay: Relay, client: RelayClient, login: P256.Signing.PrivateKey, git: P256.Signing.PrivateKey, socket: String
        var context: CheckContext {
            CheckContext(keyBlobs: ["login": SSHSignature.p256PublicKeyBlob(x963: login.publicKey.x963Representation),
                                    "git": SSHSignature.p256PublicKeyBlob(x963: git.publicKey.x963Representation)], hostPins: [:])
        }

        func next() async throws -> SignRequest {
            for _ in 0..<100 {
                if let r = try await client.pending().first { return r }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            throw WireError("no request came")
        }
    }

    private func pairedRelay(maxRequests: Int = 20) async throws -> Paired {
        let port = try freePort()
        let base = "http://127.0.0.1:\(port)"
        let config = """
        {"name":"mac-test","url":"\(base)","listen":"127.0.0.1:\(port)","allow_from":[],"ntfy_url":"",
         "timeout_seconds":30,"rate":{"max":\(maxRequests),"window_seconds":600}}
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
        return Paired(relay: relay, client: client, login: login, git: git, socket: run + "/agent.sock")
    }

    func testGitSignatureEndToEnd() async throws {
        let paired = try await pairedRelay()
        let relay = paired.relay, client = paired.client, git = paired.git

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
                                                env: ["SSH_AUTH_SOCK": paired.socket], wait: false)

        // The phone side: find the request, check it, approve it.
        let req = try await paired.next()
        XCTAssertEqual(req.key, "git")
        let signed = try await client.fetch(req.id)
        XCTAssertTrue(signed.verify(with: relay))
        let review = Checks.review(try signed.request(), relay: relay,
                                   context: paired.context)
        XCTAssertEqual(review.status, .approvable)
        XCTAssertEqual(review.title, "End to end test commit")
        let data = try XCTUnwrap(Data(base64Encoded: req.data))
        let blob = SSHSignature.ecdsaP256Blob(raw: try git.signature(for: data).rawRepresentation)
        let after = try await client.answer(req.id, approve: true, signature: blob)
        XCTAssertEqual(after.state, "approved")

        signer.waitForEnd()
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
        verify.waitForEnd()
        XCTAssertEqual(verify.terminationStatus, 0, String(data: vOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")

        // A replayed answer is refused: the request is no longer pending.
        do {
            _ = try await client.answer(req.id, approve: true, signature: blob)
            XCTFail("a second answer was accepted")
        } catch let e as RelayError {
            XCTAssertEqual(e.status, 409)
        }
    }

    /// Real commits through the wrapper and the relay. The changed files that the device finds are those
    /// of `git diff`, and the ID that it computes after its signature is the one that git gives.
    func testChangedFilesAndIDsAreThoseOfGit() async throws {
        let paired = try await pairedRelay(maxRequests: 200)
        let steps = [
            "mkdir -p a/b 'sp ace' same/deep; echo 1 | tee a/b/one two t.c 'sp ace/é' same/deep/x >/dev/null; git add -A; git commit -S -m root",
            "echo 2 > a/b/one; echo 1 > a-b; echo 1 > a/b.c; git add -A; git commit -S -m 'change and add'",
            "rm two; mkdir -p two/three; echo 1 > two/three/four; rm -r a; echo 1 > a; git add -A; git commit -S -m 'files and folders'",
            "git commit -S --allow-empty -m empty",
            "chmod +x t.c; ln -s t.c link; git add -A; git update-index --add --cacheinfo 160000,$(git rev-parse HEAD),mod; git commit -S -m modes",
            "git checkout -q -f -b side HEAD~2; echo 1 > \"$(printf 'x\\001\\ny')\"; git add -A; git commit -S -m 'odd name'",
            "echo 1 > on-side; git add -A; git commit -S --amend -m 'amended'",
            "git merge -S --no-ff -m merge main",
            "echo 9 > on-side; git -c i18n.commitEncoding=ISO-8859-1 commit -S -a -m 'with an encoding header'",
            "git rm -rq --cached .; git commit -S -m 'an empty tree'",
            "git tag -s -m 'a tag' v1",
            "mkdir many; for i in $(seq 2000); do : > many/$i; done; git add many; git commit -S -m 'too many'",
        ]
        let pub = SSHSignature.p256PublicKeyBlob(x963: paired.git.publicKey.x963Representation)
        for (format, prefer) in [("sha1", ""), ("sha1", "git"), ("sha256", ""), ("sha256", "git")] {
            let repo = dir.appendingPathComponent("repo-\(format)-\(prefer)")
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            func sh(_ script: String, wait: Bool = true) throws -> (Process, Pipe) {
                try self.run("/bin/sh", ["-c", "cd \(repo.path) && { \(script); }"], env: [
                    "SSH_AUTH_SOCK": paired.socket, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "AGENT_SIGN_PREFER": "",
                ], wait: wait)
            }
            func output(_ script: String) throws -> Data {
                let (p, out) = try sh(script)
                let d = out.fileHandleForReading.readDataToEndOfFile()
                XCTAssertEqual(p.terminationStatus, 0, "\(script): \(String(decoding: d, as: UTF8.self))")
                return d
            }
            _ = try output("""
            git init -q -b main --object-format=\(format) && git config user.name T && git config user.email t@example.com &&
            git config gpg.format ssh && git config gpg.ssh.program '\(gitBin)' && git config agent-sign.prefer '\(prefer)' &&
            git config user.signingkey 'key::\(try line(for: paired.git, "iphone-agent-sign-git"))'
            """)
            for step in steps {
                let (p, out) = try sh(step, wait: false)
                let r = try await paired.next()
                let payload = try XCTUnwrap(r.payload.flatMap { Data(base64Encoded: $0) })
                XCTAssertEqual(SSHSig(try XCTUnwrap(Data(base64Encoded: r.data)))?.hash.hex, CommitProof.signedHash(payload))
                let files = CommitProof.check(payload: payload, objects: r.objects)
                let blob = SSHSignature.ecdsaP256Blob(raw: try paired.git.signature(for: try XCTUnwrap(Data(base64Encoded: r.data))).rawRepresentation)
                _ = try await paired.client.answer(r.id, approve: true, signature: blob)
                p.waitForEnd()
                XCTAssertEqual(p.terminationStatus, 0, "\(step): \(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))")

                let isTag = step.hasPrefix("git tag")
                let id = String(decoding: try output("git rev-parse \(isTag ? "v1" : "HEAD")"), as: UTF8.self).trimmingCharacters(in: .newlines)
                XCTAssertEqual(GitObjectID.signed(payload: payload, publicKey: pub, signature: blob), id, step)
                if isTag { XCTAssertEqual(files, .none(.notACommit)); continue }
                if step.contains("too many") { XCTAssertEqual(files, .none(.tooMany)); continue }
                let head = try XCTUnwrap(CommitHead(payload))
                let parents = String(decoding: try output("git log -1 --format=%T%n%P"), as: UTF8.self).split(whereSeparator: \.isWhitespace).map(String.init)
                XCTAssertEqual([head.tree] + head.parents, parents)
                let old = head.parents.first ?? "$(git hash-object -t tree /dev/null)"
                XCTAssertEqual(files, .list(Self.changes(try output("git diff --raw -z --no-renames --no-abbrev \(old) HEAD"))), "\(format) \(step)")
            }
        }
    }

    /// Reads `git diff --raw -z`: ":<old mode> <new mode> <old id> <new id> <status>\0<path>\0".
    private static func changes(_ raw: Data) -> [ChangedFile] {
        let kinds: [Substring: ChangedFile.Kind] = ["100644": .file, "100755": .executable, "120000": .link, "160000": .submodule]
        let parts = raw.split(separator: 0)
        return stride(from: 0, to: parts.count - 1, by: 2).map { i in
            let f = String(decoding: parts[i].dropFirst(), as: UTF8.self).split(separator: " ")
            let file = ChangedFile(path: [UInt8](parts[i + 1]), old: kinds[f[0]], new: kinds[f[1]], contentChanged: f[2] != f[3])
            XCTAssertEqual(file.change, f[4] == "A" ? .added : f[4] == "D" ? .deleted : .changed)
            return file
        }
    }

    /// Method ssh-ca end to end: `agent-sign cert` asks, the phone side builds the certificate in
    /// Swift, the Go relay verifies it, and the client writes a file that ssh-keygen reads.
    func testCertificateEndToEnd() async throws {
        let port = try freePort()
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

        asker.waitForEnd()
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
