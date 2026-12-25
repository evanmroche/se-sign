#if !os(iOS)
import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// End to end on Linux, against containers from `e2e/run.sh up`: a server ("server", OpenSSH 10)
/// with the session cap, and a relay machine ("build-vm", OpenSSH 9.6) running the relay and the
/// unlock helper from `contrib/`. This test plays the phone with software keys.
/// It runs only when AGENT_SIGN_E2E=1.
final class LinuxE2ETests: XCTestCase {
    struct SoftSigner: TransportSigner {
        let key = P256.Signing.PrivateKey()
        var publicPoint: Data? { key.publicKey.x963Representation }
        func sign(_ data: Data) throws -> Data { try key.signature(for: data).derRepresentation }
    }

    static let login = P256.Signing.PrivateKey()
    static let git = P256.Signing.PrivateKey()
    static let ca = P256.Signing.PrivateKey()
    static let phone = SoftSigner()
    static var relay: Relay?

    static func blob(_ k: P256.Signing.PrivateKey) -> Data { SSHSignature.p256PublicKeyBlob(x963: k.publicKey.x963Representation) }
    static func line(_ k: P256.Signing.PrivateKey, _ c: String) -> String { try! SSHPublicKey(blob: blob(k)).line(comment: c) }
    static var context: CheckContext {
        CheckContext(keyBlobs: ["login": blob(login), "git": blob(git), "ssh-ca": blob(ca)], hostPins: pins)
    }
    static var pins: [String: String] = [:]

    /// Exit flags set by each process's terminationHandler, which runs on its own queue. Waiting
    /// on these never depends on the calling thread's run loop.
    final class Exits: @unchecked Sendable {
        private var done: Set<Int32> = []
        private let lock = NSLock()
        func mark(_ pid: Int32) { lock.lock(); done.insert(pid); lock.unlock() }
        func isDone(_ pid: Int32) -> Bool { lock.lock(); defer { lock.unlock() }; return done.contains(pid) }
    }
    static let exits = Exits()

    @discardableResult
    static func docker(_ args: [String], stdin: String? = nil, wait: Bool = true) throws -> (Process, Pipe) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/docker")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.terminationHandler = { exits.mark($0.processIdentifier) }
        if let stdin {
            let inp = Pipe()
            p.standardInput = inp
            try p.run()
            inp.fileHandleForWriting.write(Data(stdin.utf8))
            try inp.fileHandleForWriting.close()
        } else {
            try p.run()
        }
        if wait { while !exits.isDone(p.processIdentifier) { usleep(20_000) } }
        return (p, out)
    }

    static func output(_ pipe: Pipe) -> String {
        String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }

    /// Pairs once, and installs the keys on the server and the relay machine as contrib/README.md describes.
    override func setUp() async throws {
        guard ProcessInfo.processInfo.environment["AGENT_SIGN_E2E"] == "1" else { throw XCTSkip("AGENT_SIGN_E2E is not set") }
        if Self.relay != nil { return }
        let (_, out) = try Self.docker(["exec", "agentsign-build-vm", "/usr/local/bin/agent-sign", "pair"])
        let text = Self.output(out)
        let link = try XCTUnwrap(text.split(separator: "\n").first { $0.hasPrefix("agentsign://") }.map(String.init), text)
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(string: link)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let relay = Relay(name: "build-vm", url: URL(string: "http://127.0.0.1:17443")!, key: try XCTUnwrap(q["key"]))
        let res = try await RelayClient(relay: relay, signer: Self.phone).pair(
            code: try XCTUnwrap(q["code"]), device: "e2e", apnsToken: "", apnsEnv: "development",
            keys: ["login": Self.line(Self.login, "iphone-agent-sign-login"), "git": Self.line(Self.git, "iphone-agent-sign-git"),
                   "ssh-ca": Self.line(Self.ca, "iphone-agent-sign-ca")],
            transportKey: Self.phone.publicPoint!)
        XCTAssertEqual(res.rk, relay.rk)
        let opts = "no-agent-forwarding,no-port-forwarding,no-X11-forwarding"
        let ak = """
        from="10.77.0.20",\(opts) \(Self.line(Self.login, "iphone-agent-sign-login"))
        cert-authority,principals="agent-sign-build-vm",from="10.77.0.20",\(opts) \(Self.line(Self.ca, "iphone-agent-sign-ca"))

        """
        try Self.docker(["exec", "-i", "agentsign-server", "sh", "-c", "cat > /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys"], stdin: ak)
        let caFP = try SSHPublicKey(blob: Self.blob(Self.ca)).fingerprint
        try Self.docker(["exec", "-i", "agentsign-server", "sh", "-c", "cat > /etc/agent-sign/ca.fp"], stdin: caFP + "\n")
        try Self.docker(["exec", "-i", "agentsign-build-vm", "sh", "-c", "cat > /etc/agent-sign/login.pub && chmod 644 /etc/agent-sign/login.pub"],
                        stdin: Self.line(Self.login, "iphone-agent-sign-login") + "\n")
        Self.relay = relay
    }

    var client: RelayClient { RelayClient(relay: Self.relay!, signer: Self.phone) }

    /// Waits for a process without blocking the thread. A blocking waitUntilExit() inside an
    /// async test can miss the exit and hang.
    func finish(_ p: Process, timeout: Double = 120) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !Self.exits.isDone(p.processIdentifier) {
            if Date() > end { p.terminate(); throw RelayError("process did not exit in \(Int(timeout)) s") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Waits for the next pending request, reviews it, and returns it with its review.
    func nextRequest() async throws -> (SignRequest, Review) {
        for _ in 0..<100 {
            if let r = try await client.pending().first {
                return (r, Checks.review(r, relay: Self.relay!, context: Self.context))
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        throw RelayError("no request arrived")
    }

    func ssh(_ args: [String]) -> [String] {
        ["exec", "-u", "agent", "-e", "XDG_RUNTIME_DIR=/run/user/1000", "agentsign-build-vm", "/usr/bin/ssh", "-F", "/etc/ssh/ssh_config"] + args
    }

    // MARK: Tests

    /// A per-login `ssh server` through the relay: OpenSSH 9.6 to 10.0, hostbound, session-bind.
    func test1LoginThroughThePhone() async throws {
        let (p, out) = try Self.docker(ssh(["-o", "IdentityAgent=/run/agent-sign/agent.sock",
                                            "-o", "IdentityFile=/etc/agent-sign/login.pub",
                                            "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "BatchMode=yes",
                                            "server", "echo", "LOGIN-OK", "$(hostname)"]), wait: false)
        let (r, v) = try await nextRequest()
        XCTAssertEqual(r.key, "login")
        XCTAssertEqual(v.status, .approvable, "\(v.status)")
        XCTAssertNotNil(v.unknownHostKey)
        XCTAssertEqual(v.suggestedHostName, "server")
        // Trust it, as the card does, and check the title names it.
        Self.pins[try XCTUnwrap(v.unknownHostKey)] = "server"
        XCTAssertEqual(Checks.review(r, relay: Self.relay!, context: Self.context).title, "root@server")
        let data = try XCTUnwrap(Data(base64Encoded: r.data))
        _ = try await client.answer(r.id, approve: true, signature: SSHSignature.ecdsaP256Blob(raw: try Self.login.signature(for: data).rawRepresentation))
        try await finish(p)
        let text = Self.output(out)
        XCTAssertEqual(p.terminationStatus, 0, text)
        XCTAssertTrue(text.contains("LOGIN-OK server"), text)
    }

    /// agent-sign-unlock with a short certificate, then the server's cap ends the open master on time.
    func test2UnlockAndHostCap() async throws {
        let (p, out) = try Self.docker(["exec", "-u", "agent", "-e", "XDG_RUNTIME_DIR=/run/user/1000",
                                        "-e", "SSH_AUTH_SOCK=/run/agent-sign/agent.sock", "agentsign-build-vm", "/usr/local/bin/agent-sign-unlock"], wait: false)
        let (r, v) = try await nextRequest()
        XCTAssertEqual(r.key, "ssh-ca")
        XCTAssertEqual(v.status, .approvable, "\(v.status)")
        // 75 seconds, shorter than the card offers, so the test does not wait 15 minutes.
        let now = UInt64(Date().timeIntervalSince1970)
        let until = now + 75
        let f = SSHCertificate.Fields(subject: try XCTUnwrap(Data(base64Encoded: r.data)), caKey: Self.blob(Self.ca),
                                      serial: SSHCertificate.randomUInt64(), keyID: "agent-sign build-vm req=\(r.id) until=\(until)",
                                      principal: "agent-sign-build-vm", validAfter: now - 60, validBefore: until)
        let cert = try SSHCertificate.build(f) { SSHSignature.ecdsaP256Blob(raw: try Self.ca.signature(for: $0).rawRepresentation) }
        _ = try await client.answer(r.id, approve: true, signature: cert)
        try await finish(p)
        let unlockText = Self.output(out)
        XCTAssertEqual(p.terminationStatus, 0, unlockText)
        XCTAssertTrue(unlockText.contains("Unlocked until"), unlockText)

        // The agent's plain `ssh server` rides the master.
        let (m, mout) = try Self.docker(ssh(["server", "echo", "VIA-MASTER"]))
        XCTAssertEqual(m.terminationStatus, 0, Self.output(mout))
        // A long command keeps the master busy, so its own idle timer cannot close it.
        // Only the server's cap can end it now.
        let (busy, _) = try Self.docker(ssh(["server", "sleep", "300"]), wait: false)
        try await Task.sleep(nanoseconds: 1_000_000_000)

        // Before the end: the cap keeps it, and reads the end time from sshd's own line.
        let (_, keep) = try Self.docker(["exec", "agentsign-server", "/usr/local/sbin/agent-sign-session-cap"])
        let keepText = Self.output(keep)
        XCTAssertTrue(keepText.contains("keep: 10.77.0.20:") && keepText.contains("until"), keepText)

        // After the end: the cap ends it, and the master is gone.
        let wait = Int(until) - Int(Date().timeIntervalSince1970) + 3
        if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000) }
        let (_, end) = try Self.docker(["exec", "agentsign-server", "/usr/local/sbin/agent-sign-session-cap"])
        let endText = Self.output(end)
        XCTAssertTrue(endText.contains("certificate window ended"), endText)
        try await Task.sleep(nanoseconds: 2_000_000_000)
        try await finish(busy, timeout: 30)
        XCTAssertNotEqual(busy.terminationStatus, 0, "the busy session was not ended")
        let (after, aout) = try Self.docker(ssh(["-o", "BatchMode=yes", "server", "echo", "STILL-OPEN"]))
        XCTAssertNotEqual(after.terminationStatus, 0, "the master outlived its certificate: \(Self.output(aout))")
    }

    /// git commit -S through agent-sign-git, then git verifies it.
    func test3GitSignature() async throws {
        let gitLine = Self.line(Self.git, "iphone-agent-sign-git")
        let script = """
        set -e
        cd /tmp && rm -rf repo && git init -q repo && cd repo
        git config user.name 'E2E Test' && git config user.email e2e@example.com
        git config gpg.format ssh && git config gpg.ssh.program /usr/local/bin/agent-sign-git
        git config user.signingkey 'key::\(gitLine)'
        git remote add origin 'https://e2e-token@github.com/acme/widgets.git'
        echo hi > f && git add f
        SSH_AUTH_SOCK=/run/agent-sign/agent.sock git commit -q -S -m 'Signed through the phone'
        echo 'e2e@example.com namespaces="git" \(gitLine)' > ../allowed
        git -c gpg.ssh.allowedSignersFile=../allowed log -1 --format='%G? %s'
        """
        let (p, out) = try Self.docker(["exec", "-u", "agent", "-i", "agentsign-build-vm", "sh"], stdin: script, wait: false)
        let (r, v) = try await nextRequest()
        XCTAssertEqual(r.key, "git")
        XCTAssertEqual(v.status, .approvable, "\(v.status)")
        XCTAssertEqual(v.title, "Signed through the phone")
        // The remote reaches the card without its token. The relay runs as a user of its own, with no
        // ptrace access to the agent's processes, so it cannot read the folder and the card has none.
        XCTAssertEqual(r.remote, "https://github.com/acme/widgets.git")
        XCTAssertTrue(v.rows.contains { $0.label == "Repo" && $0.value == "github.com/acme/widgets" && $0.style == .vmSays })
        XCTAssertEqual(r.caller?.cwd ?? "", "")
        XCTAssertFalse(v.rows.contains { $0.label == "Folder" })
        let data = try XCTUnwrap(Data(base64Encoded: r.data))
        _ = try await client.answer(r.id, approve: true, signature: SSHSignature.ecdsaP256Blob(raw: try Self.git.signature(for: data).rawRepresentation))
        try await finish(p)
        let text = Self.output(out)
        XCTAssertEqual(p.terminationStatus, 0, text)
        XCTAssertTrue(text.contains("G Signed through the phone"), text)
    }

    /// A user outside the agent-sign group cannot reach the agent socket at all.
    func test4OtherUsersAreRefused() throws {
        try Self.docker(["exec", "agentsign-build-vm", "sh", "-c", "id nobody2 >/dev/null 2>&1 || useradd -M nobody2"])
        let (p, out) = try Self.docker(["exec", "-u", "nobody2", "-e", "SSH_AUTH_SOCK=/run/agent-sign/agent.sock", "agentsign-build-vm", "ssh-add", "-L"])
        XCTAssertNotEqual(p.terminationStatus, 0)
        XCTAssertTrue(Self.output(out).lowercased().contains("permission denied") || Self.output(out).contains("Error connecting"), Self.output(out))
    }

    /// The optional short cap for the per-login key: a busy session is ended once it is older
    /// than the cap (5 seconds here, 15 minutes by default). It uses the cap's LOGIN_FP_FILE option.
    func test5PerLoginKeyCap() async throws {
        let fp = try SSHPublicKey(blob: Self.blob(Self.login)).fingerprint
        try Self.docker(["exec", "-i", "agentsign-server", "sh", "-c", "cat > /etc/agent-sign/login.fp"], stdin: fp + "\n")
        // A second config: the usual one plus the per-login key with a 5-second cap.
        try Self.docker(["exec", "agentsign-server", "sh", "-c",
                         "{ cat /etc/agent-sign/session-cap.conf; echo LOGIN_FP_FILE=/etc/agent-sign/login.fp; echo LOGIN_MAX=5; } > /etc/agent-sign/session-cap-login.conf"])
        defer { _ = try? Self.docker(["exec", "agentsign-server", "rm", "-f", "/etc/agent-sign/login.fp", "/etc/agent-sign/session-cap-login.conf"]) }
        let cap = ["exec", "agentsign-server", "/usr/local/sbin/agent-sign-session-cap", "-c", "/etc/agent-sign/session-cap-login.conf"]
        let (busy, _) = try Self.docker(ssh(["-o", "IdentityAgent=/run/agent-sign/agent.sock",
                                              "-o", "IdentityFile=/etc/agent-sign/login.pub",
                                              "-o", "ControlMaster=no", "-o", "ControlPath=none", "-o", "BatchMode=yes",
                                              "server", "sleep", "300"]), wait: false)
        let (r, v) = try await nextRequest()
        XCTAssertEqual(v.status, .approvable, "\(v.status)")
        let data = try XCTUnwrap(Data(base64Encoded: r.data))
        _ = try await client.answer(r.id, approve: true, signature: SSHSignature.ecdsaP256Blob(raw: try Self.login.signature(for: data).rawRepresentation))
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let (_, keep) = try Self.docker(cap)
        XCTAssertTrue(Self.output(keep).contains("keep: 10.77.0.20:"), Self.output(keep))
        try await Task.sleep(nanoseconds: 4_000_000_000)
        let (_, end) = try Self.docker(cap)
        XCTAssertTrue(Self.output(end).contains("per-login key cap"), Self.output(end))
        try await finish(busy, timeout: 30)
        XCTAssertNotEqual(busy.terminationStatus, 0, "the per-login session was not ended")
    }
}
#endif
