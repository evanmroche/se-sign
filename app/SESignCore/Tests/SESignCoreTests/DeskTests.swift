#if os(macOS)
import CryptoKit
import Foundation
import XCTest
@testable import SESignCore

/// The desk signer against a real ssh-agent with a software key (a stand-in for the YubiKey,
/// which needs a touch), and against the real relay when SESIGN_RELAY_BIN and SESIGN_GIT_BIN are set.
final class DeskTests: XCTestCase {
    var dir = URL(fileURLWithPath: "/tmp")
    var agentPID: Int32 = 0
    var sock = ""

    func sh(_ cmd: String, env: [String: String] = [:]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", cmd]
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        // Exit by handler, not waitUntilExit(), which can miss the exit inside an async test.
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        try p.run()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        guard done.wait(timeout: .now() + 60) == .success else {
            p.terminate()
            throw WireError("command timed out: \(cmd.prefix(60))")
        }
        return (p.terminationStatus, text)
    }

    /// Waits for a background process by polling, without blocking the thread.
    func finish(_ p: Process, timeout: Double = 60) async throws {
        let end = Date().addingTimeInterval(timeout)
        while p.isRunning {
            if Date() > end { p.terminate(); throw WireError("process did not exit") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Mac Secure Enclave keys made "when unlocked" cannot be made or used while the screen is
    /// locked (-25308), by design. Those tests skip then.
    func skipIfScreenLocked() throws {
        let (_, out) = try sh("ioreg -n Root -d1 -a | grep -A1 IOConsoleLocked | tail -1")
        if out.contains("<true/>") { throw XCTSkip("the Mac's screen is locked: Secure Enclave keys need it unlocked") }
    }

    override func setUpWithError() throws {
        // The developer's own git config (se-sign.prefer, signing keys) must not reach the
        // commits these tests make.
        setenv("GIT_CONFIG_GLOBAL", "/dev/null", 1)
        setenv("GIT_CONFIG_NOSYSTEM", "1", 1)
        unsetenv("SE_SIGN_PREFER")
        dir = URL(fileURLWithPath: "/tmp/sdesk-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        sock = dir.appendingPathComponent("agent.sock").path
        // A real ssh-agent holding a software P-256 key, with the YubiKey 9c key's comment.
        let (st, out) = try sh("""
        ssh-keygen -q -t ecdsa -b 256 -N '' -C 'Public key for Digital Signature' -f \(dir.path)/k9c && \
        ssh-keygen -q -t ecdsa -b 256 -N '' -C 'Public key for PIV Authentication' -f \(dir.path)/k9a && \
        eval $(ssh-agent -a \(sock) -s) >/dev/null && echo $SSH_AGENT_PID && \
        SSH_AUTH_SOCK=\(sock) ssh-add -q \(dir.path)/k9c \(dir.path)/k9a
        """)
        XCTAssertEqual(st, 0, out)
        agentPID = Int32(out.split(separator: "\n").first.map(String.init) ?? "0") ?? 0
    }

    override func tearDown() {
        if agentPID > 0 { kill(agentPID, SIGTERM) }
        try? FileManager.default.removeItem(at: dir)
    }

    func testAgentListsAndSigns() throws {
        let agent = AgentClient(socketPath: sock)
        let ids = try agent.identities()
        XCTAssertEqual(ids.count, 2)
        let picked = DeskKeys.pick(from: ids)
        XCTAssertEqual(Set(picked.keys), ["yk-git", "yk-login"])
        let key = try XCTUnwrap(picked["yk-git"])
        let data = Data("sign this".utf8)
        let sig = try agent.sign(key: key.blob, data: data)
        XCTAssertTrue(try SSHPublicKey(blob: key.blob).verify(signatureBlob: sig, over: data))
        XCTAssertFalse(try SSHPublicKey(blob: key.blob).verify(signatureBlob: sig, over: Data("other".utf8)))
    }

    func testAgentRefusesUnknownKey() throws {
        let other = SSHSignature.p256PublicKeyBlob(x963: P256.Signing.PrivateKey().publicKey.x963Representation)
        XCTAssertThrowsError(try AgentClient(socketPath: sock).sign(key: other, data: Data("x".utf8)))
    }

    func testDialogTextMarksVMClaims() {
        let v = Review(method: "yk-git", status: .approvable, kindLabel: "GIT SIGNATURE", icon: "", verb: "Sign commit",
                       title: "Fix it", rows: [.init("", "Repo", "/home/x", .vmSays), .init("", "Host key", "SHA256:x", .danger)],
                       body: ["line"], unknownHostKey: nil, relayName: "r")
        let t = DialogApprover.text(v)
        XCTAssertTrue(t.contains("Repo (VM says): /home/x"))
        XCTAssertTrue(t.contains("Host key (!): SHA256:x"))
        XCTAssertTrue(t.hasPrefix("GIT SIGNATURE: Fix it"))
    }

    struct Auto: DeskApprover {
        var approve: Bool
        func ask(_ review: Review, request: SignRequest, timeout: TimeInterval) -> DeskAnswer { approve ? .approved : .denied }
        func tellRefused(_ review: Review, reason: String) {}
    }

    /// The whole desk path: git signs through se-sign-git and the relay, the desk checks the
    /// commit, the ssh-agent signs, and git verifies the result with the 9c stand-in key.
    func testDeskSignsAGitCommitThroughTheRelay() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let relayBin = env["SESIGN_RELAY_BIN"], let gitBin = env["SESIGN_GIT_BIN"] else {
            throw XCTSkip("SESIGN_RELAY_BIN and SESIGN_GIT_BIN are not set")
        }
        let port = Int.random(in: 50000..<60000)
        let base = "http://127.0.0.1:\(port)"
        let run = dir.appendingPathComponent("run").path
        try FileManager.default.createDirectory(atPath: run, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("state"), withIntermediateDirectories: true)
        try """
        {"name":"desk-test","url":"\(base)","listen":"127.0.0.1:\(port)","allow_from":[],"ntfy_url":"",
         "timeout_seconds":30,"rate":{"max":20,"window_seconds":600}}
        """.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let daemon = Process()
        daemon.executableURL = URL(fileURLWithPath: relayBin)
        daemon.arguments = ["serve", "-config", dir.appendingPathComponent("config.json").path,
                            "-state", dir.appendingPathComponent("state").path, "-run", run]
        daemon.standardOutput = FileHandle.nullDevice
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        defer { daemon.terminate() }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: run + "/control.sock") {
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        // Pair the desk: its keys come from the agent, as `se-sign-desk pair` does.
        func link() throws -> [String: String] {
            let (_, out) = try sh("\(relayBin) pair -run \(run)")
            let l = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("sesign://") }.map(String.init))
            return Dictionary(uniqueKeysWithValues: (URLComponents(string: l)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        }
        let q = try link()
        let relay = Relay(name: "desk-test", url: URL(string: base)!, key: try XCTUnwrap(q["key"]))
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let ids = DeskKeys.pick(from: try AgentClient(socketPath: sock).identities())
        var keys: [String: String] = [:]
        var stored: [DeskStore.DeskKey] = []
        for (name, id) in ids {
            let line = try SSHPublicKey(blob: id.blob).line(comment: "yubikey-\(name)")
            keys[name] = line
            stored.append(.init(name: name, line: line))
        }
        let transport = SoftwareTransport(key: P256.Signing.PrivateKey())
        _ = try await RelayClient(relay: relay, signer: transport).pair(code: try XCTUnwrap(q["code"]), device: "mac-desk", apnsToken: "",
                                                                        apnsEnv: "development", keys: keys,
                                                                        transportKey: transport.publicPoint!)
        try store.saveRelays([relay])
        try store.saveKeys(stored)

        // git signs with the 9c stand-in through se-sign-git and the relay.
        let gitLine = keys["yk-git"]!
        let repo = dir.appendingPathComponent("repo").path
        let script = """
        set -e
        git init -q \(repo) && cd \(repo)
        git config user.name T && git config user.email t@example.com
        git config gpg.format ssh && git config gpg.ssh.program \(gitBin)
        git config user.signingkey 'key::\(gitLine)'
        echo hi > f && git add f
        SSH_AUTH_SOCK=\(run)/agent.sock git commit -q -S -m 'Signed at the desk'
        echo 't@example.com namespaces="git" \(gitLine)' > ../allowed
        git -c gpg.ssh.allowedSignersFile=../allowed log -1 --format='%G? %s'
        """
        let committer = Process()
        committer.executableURL = URL(fileURLWithPath: "/bin/sh")
        committer.arguments = ["-c", script]
        let cout = Pipe()
        committer.standardOutput = cout
        committer.standardError = cout
        try committer.run()

        let desk = DeskSigner(store: store, agent: AgentClient(socketPath: sock), approver: Auto(approve: true), transport: transport)
        var log: [String] = []
        for _ in 0..<50 where log.isEmpty {
            log = await desk.pollOnce().filter { !$0.contains("presence") }.filter { !$0.contains("Cannot reach") }
            if log.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertTrue(log.first?.contains("\"Signed at the desk\": approved") == true, "\(log)")
        try await finish(committer)
        let text = String(data: cout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(committer.terminationStatus, 0, text)
        XCTAssertTrue(text.contains("G Signed at the desk"), text)
    }

    /// Two devices on one relay (design: "Several signer devices"): the phone holds git, the desk
    /// holds yk-git. Each commit reaches only the device that holds its key.
    func testPhoneAndDeskShareARelay() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let relayBin = env["SESIGN_RELAY_BIN"], let gitBin = env["SESIGN_GIT_BIN"] else {
            throw XCTSkip("SESIGN_RELAY_BIN and SESIGN_GIT_BIN are not set")
        }
        let port = Int.random(in: 50000..<60000)
        let base = "http://127.0.0.1:\(port)"
        let run = dir.appendingPathComponent("run").path
        try FileManager.default.createDirectory(atPath: run, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("state"), withIntermediateDirectories: true)
        try """
        {"name":"two","url":"\(base)","listen":"127.0.0.1:\(port)","allow_from":[],"ntfy_url":"",
         "timeout_seconds":30,"rate":{"max":20,"window_seconds":600}}
        """.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let daemon = Process()
        daemon.executableURL = URL(fileURLWithPath: relayBin)
        daemon.arguments = ["serve", "-config", dir.appendingPathComponent("config.json").path,
                            "-state", dir.appendingPathComponent("state").path, "-run", run]
        daemon.standardOutput = FileHandle.nullDevice
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        defer { daemon.terminate() }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: run + "/control.sock") {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        func link() throws -> [String: String] {
            let (_, out) = try sh("\(relayBin) pair -run \(run)")
            let l = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("sesign://") }.map(String.init))
            return Dictionary(uniqueKeysWithValues: (URLComponents(string: l)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        }

        // The phone: software keys, as LinuxE2ETests does.
        let q1 = try link()
        let relay = Relay(name: "two", url: URL(string: base)!, key: try XCTUnwrap(q1["key"]))
        let phoneGit = P256.Signing.PrivateKey()
        let phoneT = SoftwareTransport(key: P256.Signing.PrivateKey())
        let phoneGitLine = try SSHPublicKey(blob: SSHSignature.p256PublicKeyBlob(x963: phoneGit.publicKey.x963Representation))
            .line(comment: "iphone-se-sign-git")
        _ = try await RelayClient(relay: relay, signer: phoneT).pair(code: try XCTUnwrap(q1["code"]), device: "iPhone", apnsToken: "",
                                                                     apnsEnv: "development", keys: ["git": phoneGitLine],
                                                                     transportKey: phoneT.publicPoint!)
        // The desk: keys from the agent.
        let q2 = try link()
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        var keys: [String: String] = [:]
        var stored: [DeskStore.DeskKey] = []
        for (name, id) in DeskKeys.pick(from: try AgentClient(socketPath: sock).identities()) {
            let line = try SSHPublicKey(blob: id.blob).line(comment: "yubikey-\(name)")
            keys[name] = line
            stored.append(.init(name: name, line: line))
        }
        let deskT = SoftwareTransport(key: P256.Signing.PrivateKey())
        _ = try await RelayClient(relay: relay, signer: deskT).pair(code: try XCTUnwrap(q2["code"]), device: "mac-desk", apnsToken: "",
                                                                    apnsEnv: "development", keys: keys, transportKey: deskT.publicPoint!)
        try store.saveRelays([relay])
        try store.saveKeys(stored)
        let (_, listed) = try sh("SSH_AUTH_SOCK=\(run)/agent.sock ssh-add -L | awk '{print $NF}' | sort | tr '\\n' ' '")
        XCTAssertEqual(listed.trimmingCharacters(in: .whitespacesAndNewlines), "iphone-se-sign-git yubikey-yk-git yubikey-yk-login")

        func commit(_ keyLine: String, _ msg: String) throws -> Process {
            let repo = dir.appendingPathComponent("r-\(UUID().uuidString.prefix(4))").path
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", """
            set -e; git init -q \(repo) && cd \(repo) && git config user.name T && git config user.email t@example.com
            git config gpg.format ssh && git config gpg.ssh.program \(gitBin) && git config user.signingkey 'key::\(keyLine)'
            echo x > f && git add f && SSH_AUTH_SOCK=\(run)/agent.sock git commit -q -S -m '\(msg)'
            """]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            return p
        }
        let phoneClient = RelayClient(relay: relay, signer: phoneT)
        let desk = DeskSigner(store: store, agent: AgentClient(socketPath: sock), approver: Auto(approve: true), transport: deskT)

        // 1. A YubiKey commit: the desk gets it, the phone does not.
        let c1 = try commit(keys["yk-git"]!, "For the desk")
        var log: [String] = []
        for _ in 0..<50 where log.isEmpty {
            let phoneSees = try await phoneClient.pending()
            XCTAssertTrue(phoneSees.isEmpty, "the phone saw a desk request")
            log = await desk.pollOnce().filter { !$0.contains("presence") }
            if log.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertTrue(log.first?.contains("\"For the desk\": approved") == true, "\(log)")
        try await finish(c1)
        XCTAssertEqual(c1.terminationStatus, 0)

        // 2. A phone-key commit: the phone gets it, the desk does not.
        let c2 = try commit(phoneGitLine, "For the phone")
        var mine: [SignRequest] = []
        for _ in 0..<50 where mine.isEmpty {
            mine = try await phoneClient.pending()
            if mine.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        let r = try XCTUnwrap(mine.first)
        XCTAssertEqual(r.key, "git")
        XCTAssertEqual(r.device, "iPhone")
        let deskLog = await desk.pollOnce().filter { !$0.contains("presence") }
        XCTAssertTrue(deskLog.isEmpty, "the desk saw a phone request: \(deskLog)")
        let data = try XCTUnwrap(Data(base64Encoded: r.data))
        _ = try await phoneClient.answer(r.id, approve: true, signature: SSHSignature.ecdsaP256Blob(raw: try phoneGit.signature(for: data).rawRepresentation))
        try await finish(c2)
        XCTAssertEqual(c2.terminationStatus, 0)

        // 3. The desk cannot read or answer the phone's request.
        do {
            _ = try await RelayClient(relay: relay, signer: deskT).fetch(r.id)
            XCTFail("the desk read the phone's request")
        } catch let e as RelayError {
            XCTAssertEqual(e.status, 404)
        }
    }

    /// Blocks in ask until dismiss() is called, then says that it timed out.
    final class Waits: DeskApprover, @unchecked Sendable {
        let sem = DispatchSemaphore(value: 0)
        private(set) var asked = false
        private(set) var dismissed = false
        func ask(_ review: Review, request: SignRequest, timeout: TimeInterval) -> DeskAnswer {
            asked = true
            _ = sem.wait(timeout: .now() + timeout)
            return .timedOut
        }
        func tellRefused(_ review: Review, reason: String) {}
        func dismiss() { dismissed = true; sem.signal() }
    }

    /// "Ask everywhere, first Approve wins" (design: "Signing with whichever device answers
    /// first"): one commit with se-sign.prefer reaches the desk and the phone at once. The phone
    /// approves, the desk card closes, and git verifies the phone's signature. Then the desk
    /// approves one, and the phone's copy ends as "approved on mac-desk".
    func testFirstApprovalWins() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let relayBin = env["SESIGN_RELAY_BIN"], let gitBin = env["SESIGN_GIT_BIN"] else {
            throw XCTSkip("SESIGN_RELAY_BIN and SESIGN_GIT_BIN are not set")
        }
        let port = Int.random(in: 50000..<60000)
        let base = "http://127.0.0.1:\(port)"
        let run = dir.appendingPathComponent("run").path
        try FileManager.default.createDirectory(atPath: run, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("state"), withIntermediateDirectories: true)
        try """
        {"name":"race","url":"\(base)","listen":"127.0.0.1:\(port)","allow_from":[],"ntfy_url":"",
         "timeout_seconds":30,"rate":{"max":20,"window_seconds":600}}
        """.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let daemon = Process()
        daemon.executableURL = URL(fileURLWithPath: relayBin)
        daemon.arguments = ["serve", "-config", dir.appendingPathComponent("config.json").path,
                            "-state", dir.appendingPathComponent("state").path, "-run", run]
        daemon.standardOutput = FileHandle.nullDevice
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        defer { daemon.terminate() }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: run + "/control.sock") {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        func link() throws -> [String: String] {
            let (_, out) = try sh("\(relayBin) pair -run \(run)")
            let l = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("sesign://") }.map(String.init))
            return Dictionary(uniqueKeysWithValues: (URLComponents(string: l)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        }
        let q1 = try link()
        let relay = Relay(name: "race", url: URL(string: base)!, key: try XCTUnwrap(q1["key"]))
        let phoneGit = P256.Signing.PrivateKey()
        let phoneT = SoftwareTransport(key: P256.Signing.PrivateKey())
        let phoneGitLine = try SSHPublicKey(blob: SSHSignature.p256PublicKeyBlob(x963: phoneGit.publicKey.x963Representation))
            .line(comment: "iphone-se-sign-git")
        _ = try await RelayClient(relay: relay, signer: phoneT).pair(code: try XCTUnwrap(q1["code"]), device: "iPhone", apnsToken: "",
                                                                     apnsEnv: "development", keys: ["git": phoneGitLine],
                                                                     transportKey: phoneT.publicPoint!)
        let q2 = try link()
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        var keys: [String: String] = [:]
        var stored: [DeskStore.DeskKey] = []
        for (name, id) in DeskKeys.pick(from: try AgentClient(socketPath: sock).identities()) {
            let line = try SSHPublicKey(blob: id.blob).line(comment: "yubikey-\(name)")
            keys[name] = line
            stored.append(.init(name: name, line: line))
        }
        let deskT = SoftwareTransport(key: P256.Signing.PrivateKey())
        _ = try await RelayClient(relay: relay, signer: deskT).pair(code: try XCTUnwrap(q2["code"]), device: "mac-desk", apnsToken: "",
                                                                    apnsEnv: "development", keys: keys, transportKey: deskT.publicPoint!)
        try store.saveRelays([relay])
        try store.saveKeys(stored)

        let ykLine = keys["yk-git"]!
        let allowed = dir.appendingPathComponent("allowed").path
        try "t@example.com namespaces=\"git\" \(ykLine)\nt@example.com namespaces=\"git\" \(phoneGitLine)\n"
            .write(toFile: allowed, atomically: true, encoding: .utf8)
        func commit(_ msg: String) throws -> (Process, Pipe) {
            let repo = dir.appendingPathComponent("r-\(UUID().uuidString.prefix(4))").path
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", """
            set -e; git init -q \(repo) && cd \(repo) && git config user.name T && git config user.email t@example.com
            git config gpg.format ssh && git config gpg.ssh.program \(gitBin) && git config user.signingkey 'key::\(ykLine)'
            git config se-sign.prefer yk-git,git
            echo x > f && git add f && SSH_AUTH_SOCK=\(run)/agent.sock SE_SIGN_PREFER= git commit -q -S -m '\(msg)'
            git -c gpg.ssh.allowedSignersFile=\(allowed) log -1 --format='%G? %GK %s'
            """]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            try p.run()
            return (p, out)
        }
        let phoneClient = RelayClient(relay: relay, signer: phoneT)

        // 1. The phone approves first. The desk card closes by itself.
        let waits = Waits()
        let desk = DeskSigner(store: store, agent: AgentClient(socketPath: sock), approver: waits, transport: deskT)
        desk.watchInterval = 200_000_000
        let (c1, o1) = try commit("Phone wins")
        var mine: [SignRequest] = []
        for _ in 0..<50 where mine.isEmpty {
            mine = try await phoneClient.pending()
            if mine.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        let r = try XCTUnwrap(mine.first)
        XCTAssertEqual(r.key, "git")
        XCTAssertEqual(r.others, ["mac-desk"])
        let deskTask = Task { await desk.pollOnce().filter { !$0.contains("presence") } }
        for _ in 0..<50 where !waits.asked { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertTrue(waits.asked, "the desk did not show the card")
        let data = try XCTUnwrap(Data(base64Encoded: r.data))
        _ = try await phoneClient.answer(r.id, approve: true, signature: SSHSignature.ecdsaP256Blob(raw: try phoneGit.signature(for: data).rawRepresentation))
        let deskLog = await deskTask.value
        XCTAssertTrue(waits.dismissed, "the desk card stayed open")
        XCTAssertTrue(deskLog.first?.contains("approved on iPhone") == true, "\(deskLog)")
        try await finish(c1)
        let t1 = String(data: o1.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(c1.terminationStatus, 0, t1)
        XCTAssertTrue(t1.hasPrefix("G ") && t1.contains("Phone wins"), t1)

        // 2. The desk approves first. The phone's copy ends as "approved on mac-desk".
        let desk2 = DeskSigner(store: store, agent: AgentClient(socketPath: sock), approver: Auto(approve: true), transport: deskT)
        let (c2, o2) = try commit("Desk wins")
        mine = []
        for _ in 0..<50 where mine.isEmpty {
            mine = try await phoneClient.pending()
            if mine.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        let r2 = try XCTUnwrap(mine.first)
        var log: [String] = []
        for _ in 0..<50 where log.isEmpty {
            log = await desk2.pollOnce().filter { !$0.contains("presence") }
            if log.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertTrue(log.first?.contains("\"Desk wins\": approved") == true, "\(log)")
        try await finish(c2)
        let t2 = String(data: o2.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertTrue(t2.hasPrefix("G ") && t2.contains("Desk wins"), t2)
        let after = try await phoneClient.fetch(r2.id).request()
        XCTAssertEqual(after.result, "approved on mac-desk")
        let v = Checks.review(after, relay: relay, context: CheckContext(keyBlobs: ["git": SSHSignature.p256PublicKeyBlob(x963: phoneGit.publicKey.x963Representation)], hostPins: [:]))
        XCTAssertEqual(v.status, .finished("Approved on mac-desk"))
    }

    /// The desk's transport key is a real Secure Enclave key on this Mac, kept as a blob that
    /// loads again and signs.
    func testDeskTransportIsSecureEnclave() throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("no Secure Enclave") }
        let store = DeskStore(dir: dir.appendingPathComponent("se"))
        let t1 = try store.transport()
        XCTAssertTrue(t1 is EnclaveDeskTransport)
        let t2 = try store.transport()
        XCTAssertEqual(t1.publicPoint, t2.publicPoint, "the key did not persist")
        let msg = Data("call".utf8)
        let sig = try P256.Signing.ECDSASignature(derRepresentation: try t2.sign(msg))
        XCTAssertTrue(try P256.Signing.PublicKey(x963Representation: t1.publicPoint!).isValidSignature(sig, for: msg))
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("se/transport.se").path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    /// A Mac Secure Enclave signing key: made, kept as a 0600 blob, loaded again, and signing an
    /// SSH signature that verifies. (Without the Touch ID rule, which needs the owner.)
    func testMacEnclaveKeySigns() throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("no Secure Enclave") }
        try skipIfScreenLocked()
        let store = DeskStore(dir: dir.appendingPathComponent("mk"))
        let k = try store.makeEnclaveKey("mac-git", userCheck: false)
        XCTAssertTrue(k.isEnclave)
        XCTAssertTrue(k.line.hasPrefix("ecdsa-sha2-nistp256 "))
        let data = Data("commit".utf8)
        let sig = try store.enclaveSign("mac-git", data, reason: "test")
        XCTAssertTrue(try SSHPublicKey(line: k.line).verify(signatureBlob: sig, over: data))
        let attrs = try FileManager.default.attributesOfItem(atPath: store.enclaveURL("mac-git").path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        // The blob is not the private key: another Mac's Secure Enclave could not load it, and it
        // holds no raw key bytes a software P-256 key would accept.
        let blob = try Data(contentsOf: store.enclaveURL("mac-git"))
        XCTAssertThrowsError(try P256.Signing.PrivateKey(rawRepresentation: blob))
    }

    /// The desk signs a commit with the Mac's Secure Enclave key through the real relay.
    func testDeskSignsWithMacEnclaveKey() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let relayBin = env["SESIGN_RELAY_BIN"], let gitBin = env["SESIGN_GIT_BIN"] else {
            throw XCTSkip("SESIGN_RELAY_BIN and SESIGN_GIT_BIN are not set")
        }
        guard SecureEnclave.isAvailable else { throw XCTSkip("no Secure Enclave") }
        try skipIfScreenLocked()
        let port = Int.random(in: 50000..<60000)
        let base = "http://127.0.0.1:\(port)"
        let run = dir.appendingPathComponent("run").path
        try FileManager.default.createDirectory(atPath: run, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("state"), withIntermediateDirectories: true)
        try """
        {"name":"se","url":"\(base)","listen":"127.0.0.1:\(port)","allow_from":[],"ntfy_url":"",
         "timeout_seconds":30,"rate":{"max":20,"window_seconds":600}}
        """.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let daemon = Process()
        daemon.executableURL = URL(fileURLWithPath: relayBin)
        daemon.arguments = ["serve", "-config", dir.appendingPathComponent("config.json").path,
                            "-state", dir.appendingPathComponent("state").path, "-run", run]
        daemon.standardOutput = FileHandle.nullDevice
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        defer { daemon.terminate() }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: run + "/control.sock") {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let (_, out) = try sh("\(relayBin) pair -run \(run)")
        let l = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("sesign://") }.map(String.init))
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(string: l)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let relay = Relay(name: "se", url: URL(string: base)!, key: try XCTUnwrap(q["key"]))
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        let k = try store.makeEnclaveKey("mac-git", userCheck: false)
        // A YubiKey key that is not in the agent, to check the missing-YubiKey path too.
        let absent = try SSHPublicKey(blob: SSHSignature.p256PublicKeyBlob(x963: P256.Signing.PrivateKey().publicKey.x963Representation))
            .line(comment: "yubikey-yk-git")
        let t = SoftwareTransport(key: P256.Signing.PrivateKey())
        _ = try await RelayClient(relay: relay, signer: t).pair(code: try XCTUnwrap(q["code"]), device: "mac-desk", apnsToken: "",
                                                                apnsEnv: "development", keys: ["mac-git": k.line, "yk-git": absent],
                                                                transportKey: t.publicPoint!)
        try store.saveRelays([relay])
        try store.saveKeys([k, .init(name: "yk-git", line: absent, source: .agent)])
        let desk = DeskSigner(store: store, agent: AgentClient(socketPath: sock), approver: Auto(approve: true), transport: t)

        func commit(_ keyLine: String, _ msg: String) throws -> (Process, Pipe) {
            let repo = dir.appendingPathComponent("r-\(UUID().uuidString.prefix(4))").path
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", """
            set -e; git init -q \(repo) && cd \(repo) && git config user.name T && git config user.email t@example.com
            git config gpg.format ssh && git config gpg.ssh.program \(gitBin) && git config user.signingkey 'key::\(keyLine)'
            echo x > f && git add f && SSH_AUTH_SOCK=\(run)/agent.sock git commit -q -S -m '\(msg)'
            echo 't@example.com namespaces="git" \(keyLine)' > ../allowed-\(UUID().uuidString.prefix(4))
            git -c gpg.ssh.allowedSignersFile=$(ls -t ../allowed-* | head -1) log -1 --format='%G? %s'
            """]
            let o = Pipe()
            p.standardOutput = o
            p.standardError = o
            try p.run()
            return (p, o)
        }
        func drain() async throws -> [String] {
            var log: [String] = []
            for _ in 0..<50 where log.isEmpty {
                log = await desk.pollOnce().filter { !$0.contains("presence") }
                if log.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
            }
            return log
        }

        // 1. The Mac's Secure Enclave key signs.
        let (c1, o1) = try commit(k.line, "Signed by the Mac enclave")
        let log1 = try await drain()
        XCTAssertTrue(log1.first?.contains("approved") == true, "\(log1)")
        try await finish(c1)
        let t1 = String(data: o1.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertTrue(t1.contains("G Signed by the Mac enclave"), t1)

        // 2. A YubiKey key that is not plugged in: refused at once, and git fails cleanly.
        let (c2, _) = try commit(absent, "Needs the YubiKey")
        let log2 = try await drain()
        XCTAssertTrue(log2.first?.contains("YubiKey missing") == true, "\(log2)")
        try await finish(c2)
        XCTAssertNotEqual(c2.terminationStatus, 0)
    }

    /// Presence sensing reads real values on this Mac.
    /// The real PIN path: ssh-add runs se-sign-desk as its askpass helper, which reads the PIN
    /// from the pipe. A passphrase key file stands in for the PKCS#11 library.
    func testYubiKeyLoaderPassesThePINThroughAPipe() throws {
        let desk = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/se-sign-desk").path
        guard FileManager.default.isExecutableFile(atPath: desk) else { throw XCTSkip("build se-sign-desk first") }
        let (st, out) = try sh("ssh-keygen -q -t ecdsa -N 'pin-4711' -C pinned -f \(dir.path)/pk")
        XCTAssertEqual(st, 0, out)
        // A stand-in ssh-add: "-e LIB" succeeds, "-s LIB" adds the passphrase key with the real ssh-add.
        let fake = dir.appendingPathComponent("ssh-add").path
        try "#!/bin/sh\n[ \"$1\" = -e ] && exit 0\nexec /usr/bin/ssh-add \(dir.path)/pk\n"
            .write(toFile: fake, atomically: true, encoding: .utf8)
        chmod(fake, 0o755)
        let saved = (YubiKeyLoader.sshAdd, YubiKeyLoader.askpass)
        YubiKeyLoader.sshAdd = fake
        YubiKeyLoader.askpass = desk
        setenv("SESIGN_PKCS11", fake, 1)
        defer { YubiKeyLoader.sshAdd = saved.0; YubiKeyLoader.askpass = saved.1; unsetenv("SESIGN_PKCS11") }
        XCTAssertNotNil(YubiKeyLoader.load(pin: "wrong-1", agentSocket: sock))
        XCTAssertNil(YubiKeyLoader.load(pin: "pin-4711", agentSocket: sock))
        let (_, listed) = try sh("SSH_AUTH_SOCK=\(sock) ssh-add -L")
        XCTAssertTrue(listed.contains(" pinned"), listed)
    }

    final class PINApprover: DeskApprover, @unchecked Sendable {
        var pins: [String]
        var notes: [String] = []
        init(pins: [String]) { self.pins = pins }
        func ask(_ review: Review, request: SignRequest, timeout: TimeInterval) -> DeskAnswer { .approved }
        func tellRefused(_ review: Review, reason: String) {}
        func askPIN(_ review: Review, request: SignRequest, timeout: TimeInterval, note: String) -> DeskPINAnswer {
            notes.append(note)
            return pins.isEmpty ? .timedOut : .pin(pins.removeFirst())
        }
    }

    /// A YubiKey that is plugged in but not in the agent: the card asks for the PIN, a wrong PIN
    /// asks again with a warning, the right one loads it, and the request is signed.
    func testDeskLoadsTheYubiKeyWithAPIN() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let relayBin = env["SESIGN_RELAY_BIN"], let gitBin = env["SESIGN_GIT_BIN"] else {
            throw XCTSkip("SESIGN_RELAY_BIN and SESIGN_GIT_BIN are not set")
        }
        let port = Int.random(in: 50000..<60000)
        let base = "http://127.0.0.1:\(port)"
        let run = dir.appendingPathComponent("run").path
        try FileManager.default.createDirectory(atPath: run, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("state"), withIntermediateDirectories: true)
        try """
        {"name":"pin","url":"\(base)","listen":"127.0.0.1:\(port)","allow_from":[],"ntfy_url":"",
         "timeout_seconds":30,"rate":{"max":20,"window_seconds":600}}
        """.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let daemon = Process()
        daemon.executableURL = URL(fileURLWithPath: relayBin)
        daemon.arguments = ["serve", "-config", dir.appendingPathComponent("config.json").path,
                            "-state", dir.appendingPathComponent("state").path, "-run", run]
        daemon.standardOutput = FileHandle.nullDevice
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        defer { daemon.terminate() }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: run + "/control.sock") {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let (_, link) = try sh("\(relayBin) pair -run \(run)")
        let l = try XCTUnwrap(link.split(separator: "\n").first { $0.hasPrefix("sesign://") }.map(String.init))
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(string: l)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let relay = Relay(name: "pin", url: URL(string: base)!, key: try XCTUnwrap(q["key"]))
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        var keys: [String: String] = [:]
        var stored: [DeskStore.DeskKey] = []
        for (name, id) in DeskKeys.pick(from: try AgentClient(socketPath: sock).identities()) {
            let line = try SSHPublicKey(blob: id.blob).line(comment: "yubikey-\(name)")
            keys[name] = line
            stored.append(.init(name: name, line: line))
        }
        let transport = SoftwareTransport(key: P256.Signing.PrivateKey())
        _ = try await RelayClient(relay: relay, signer: transport).pair(code: try XCTUnwrap(q["code"]), device: "mac-desk", apnsToken: "",
                                                                        apnsEnv: "development", keys: keys, transportKey: transport.publicPoint!)
        try store.saveRelays([relay])
        try store.saveKeys(stored)
        // The YubiKey "forgot" its keys: they leave the agent.
        let (dst, dout) = try sh("SSH_AUTH_SOCK=\(sock) ssh-add -D")
        XCTAssertEqual(dst, 0, dout)

        let approver = PINApprover(pins: ["0000", "123456"])
        let desk = DeskSigner(store: store, agent: AgentClient(socketPath: sock), approver: approver, transport: transport)
        desk.yubiKeyPlugged = { true }
        desk.pinTries = YubiKeyPINTries()
        var tried: [String] = []
        let keyDir = dir.path
        desk.loadYubiKey = { pin, agentSock in
            tried.append(pin)
            guard pin == "123456" else { return "Could not add card" }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-add")
            p.arguments = ["-q", keyDir + "/k9c", keyDir + "/k9a"]
            p.environment = ["SSH_AUTH_SOCK": agentSock]
            try? p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0 ? nil : "ssh-add failed"
        }
        // The presence report lists the YubiKey keys although the agent holds none: it is plugged in.
        XCTAssertEqual(desk.availableKeys(unlocked: true), ["yk-git", "yk-login"])

        let payload = Data("tree \(String(repeating: "1", count: 40))\nauthor A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nNeeds the PIN\n".utf8)
        let agentSock = run + "/agent.sock"
        let signer = Process()
        signer.executableURL = URL(fileURLWithPath: "/bin/sh")
        // se-sign-git sends the payload, then ssh-keygen signs through the relay with yk-git.
        try payload.write(to: dir.appendingPathComponent("msg"))
        try keys["yk-git"]!.write(toFile: dir.path + "/yk.pub", atomically: true, encoding: .utf8)
        signer.arguments = ["-c", "SSH_AUTH_SOCK=\(agentSock) SE_SIGN_PREFER= \(gitBin) -Y sign -n git -f \(dir.path)/yk.pub \(dir.path)/msg"]
        signer.standardOutput = FileHandle.nullDevice
        signer.standardError = FileHandle.nullDevice
        try signer.run()
        var log: [String] = []
        for _ in 0..<50 where log.isEmpty {
            log = await desk.pollOnce().filter { !$0.contains("presence") }
            if log.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertTrue(log.first?.contains("approved (YubiKey loaded)") == true, "\(log)")
        XCTAssertEqual(tried, ["0000", "123456"])
        XCTAssertEqual(approver.notes.count, 2, "\(approver.notes)")
        XCTAssertTrue(approver.notes.last?.contains("locks after 3 wrong PINs") == true, "\(approver.notes)")
        try await finish(signer)
        XCTAssertEqual(signer.terminationStatus, 0)
    }

    /// Runs only with a YubiKey plugged in (SESIGN_YUBIKEY_PLUGGED=1): the USB check finds it.
    func testFindsAPluggedInYubiKey() throws {
        guard ProcessInfo.processInfo.environment["SESIGN_YUBIKEY_PLUGGED"] == "1" else {
            throw XCTSkip("SESIGN_YUBIKEY_PLUGGED is not set")
        }
        XCTAssertTrue(YubiKeyLoader.isPluggedIn())
    }

    func testKnownHostsNamesAHostKey() throws {
        let f = dir.appendingPathComponent("known_hosts").path
        let k = try String(contentsOfFile: dir.appendingPathComponent("k9a.pub").path, encoding: .utf8)
            .split(separator: " ")
        let blob = try XCTUnwrap(Data(base64Encoded: String(k[1])))
        let fp = try SSHPublicKey(blob: blob).fingerprint
        try """
        # a comment
        |1|hashed= \(k[0]) \(k[1])
        @cert-authority *.example \(k[0]) \(k[1])
        10.0.0.19,build-vm \(k[0]) \(k[1])
        [build.example]:2222 \(k[0]) \(k[1])
        other \(k[0]) AAAAC3NzaC1lZDI1NTE5AAAAIEB843tnj
        """.write(toFile: f, atomically: true, encoding: .utf8)
        let saved = KnownHosts.files
        KnownHosts.files = [f]
        defer { KnownHosts.files = saved }
        XCTAssertEqual(KnownHosts.names(for: fp), ["build-vm", "build.example", "10.0.0.19"])
        XCTAssertEqual(KnownHosts.names(for: "SHA256:nope"), [])
    }

    func testPresenceSensing() throws {
        let idle = try XCTUnwrap(DeskPresence.idleSeconds())
        XCTAssertGreaterThanOrEqual(idle, 0)
        print("idle \(Int(idle)) s, locked \(DeskPresence.screenLocked()), at desk \(DeskPresence.atDesk())")
    }

    /// Picking the signer by presence: with `se-sign.prefer yk-git,git`, a commit goes to the
    /// desk's YubiKey key while the owner is at the desk, and to the phone when they are away.
    func testPickFollowsPresence() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let relayBin = env["SESIGN_RELAY_BIN"], let gitBin = env["SESIGN_GIT_BIN"] else {
            throw XCTSkip("SESIGN_RELAY_BIN and SESIGN_GIT_BIN are not set")
        }
        let port = Int.random(in: 50000..<60000)
        let base = "http://127.0.0.1:\(port)"
        let run = dir.appendingPathComponent("run").path
        try FileManager.default.createDirectory(atPath: run, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("state"), withIntermediateDirectories: true)
        try """
        {"name":"pick","url":"\(base)","listen":"127.0.0.1:\(port)","allow_from":[],"ntfy_url":"",
         "timeout_seconds":30,"rate":{"max":20,"window_seconds":600}}
        """.write(to: dir.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        let daemon = Process()
        daemon.executableURL = URL(fileURLWithPath: relayBin)
        daemon.arguments = ["serve", "-config", dir.appendingPathComponent("config.json").path,
                            "-state", dir.appendingPathComponent("state").path, "-run", run]
        daemon.standardOutput = FileHandle.nullDevice
        daemon.standardError = FileHandle.nullDevice
        try daemon.run()
        defer { daemon.terminate() }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: run + "/control.sock") {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        func link() throws -> [String: String] {
            let (_, out) = try sh("\(relayBin) pair -run \(run)")
            let l = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("sesign://") }.map(String.init))
            return Dictionary(uniqueKeysWithValues: (URLComponents(string: l)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        }
        let q1 = try link()
        let relay = Relay(name: "pick", url: URL(string: base)!, key: try XCTUnwrap(q1["key"]))
        let phoneGit = P256.Signing.PrivateKey()
        let phoneT = SoftwareTransport(key: P256.Signing.PrivateKey())
        let phoneLine = try SSHPublicKey(blob: SSHSignature.p256PublicKeyBlob(x963: phoneGit.publicKey.x963Representation))
            .line(comment: "iphone-se-sign-git")
        _ = try await RelayClient(relay: relay, signer: phoneT).pair(code: try XCTUnwrap(q1["code"]), device: "iPhone", apnsToken: "",
                                                                     apnsEnv: "development", keys: ["git": phoneLine],
                                                                     transportKey: phoneT.publicPoint!)
        let q2 = try link()
        let store = DeskStore(dir: dir.appendingPathComponent("desk"))
        var keys: [String: String] = [:]
        var stored: [DeskStore.DeskKey] = []
        for (name, id) in DeskKeys.pick(from: try AgentClient(socketPath: sock).identities()) {
            let line = try SSHPublicKey(blob: id.blob).line(comment: "yubikey-\(name)")
            keys[name] = line
            stored.append(.init(name: name, line: line))
        }
        let deskT = SoftwareTransport(key: P256.Signing.PrivateKey())
        _ = try await RelayClient(relay: relay, signer: deskT).pair(code: try XCTUnwrap(q2["code"]), device: "mac-desk", apnsToken: "",
                                                                    apnsEnv: "development", keys: keys, transportKey: deskT.publicPoint!)
        try store.saveRelays([relay])
        try store.saveKeys(stored)
        let desk = DeskSigner(store: store, agent: AgentClient(socketPath: sock), approver: Auto(approve: true), transport: deskT)
        let phone = RelayClient(relay: relay, signer: phoneT)

        let pickAllowed = dir.appendingPathComponent("pick-allowed").path
        try "t@example.com namespaces=\"git\" \(keys["yk-git"]!)\nt@example.com namespaces=\"git\" \(phoneLine)\n"
            .write(toFile: pickAllowed, atomically: true, encoding: .utf8)
        // user.signingkey is the phone's key. The preference asks both devices.
        func commit(_ msg: String) throws -> (Process, Pipe) {
            let repo = dir.appendingPathComponent("p-\(UUID().uuidString.prefix(4))").path
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", """
            set -e; git init -q \(repo) && cd \(repo) && git config user.name T && git config user.email t@example.com
            git config gpg.format ssh && git config gpg.ssh.program \(gitBin) && git config user.signingkey 'key::\(phoneLine)'
            git config se-sign.prefer yk-git,git
            echo x > f && git add f && SSH_AUTH_SOCK=\(run)/agent.sock git commit -q -S -m '\(msg)'
            git -c gpg.ssh.allowedSignersFile=\(pickAllowed) log -1 --format='%GK %s'
            """]
            let o = Pipe()
            p.standardOutput = o
            p.standardError = o
            try p.run()
            return (p, o)
        }

        // 1. At the desk: the desk reports presence, and the commit reaches the desk.
        desk.presenceProbe = { true }
        _ = await desk.pollOnce()
        let (c1, o1) = try commit("At the desk")
        var log: [String] = []
        for _ in 0..<50 where log.isEmpty {
            log = await desk.pollOnce().filter { !$0.contains("presence") }
            if log.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        XCTAssertTrue(log.first?.contains("\"At the desk\": approved") == true, "\(log)")
        try await finish(c1)
        let t1 = String(data: o1.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(c1.terminationStatus, 0, t1)
        XCTAssertTrue(t1.contains(try SSHPublicKey(line: keys["yk-git"]!).fingerprint), "not signed with yk-git: \(t1)")

        // 2. Away: the desk reports idle, and the same setup falls back to the phone.
        desk.presenceProbe = { false }
        _ = await desk.pollOnce()
        let (c2, _) = try commit("Away from the desk")
        var mine: [SignRequest] = []
        for _ in 0..<50 where mine.isEmpty {
            mine = try await phone.pending()
            if mine.isEmpty { try await Task.sleep(nanoseconds: 100_000_000) }
        }
        let r = try XCTUnwrap(mine.first)
        XCTAssertEqual(r.key, "git")
        let data = try XCTUnwrap(Data(base64Encoded: r.data))
        _ = try await phone.answer(r.id, approve: true, signature: SSHSignature.ecdsaP256Blob(raw: try phoneGit.signature(for: data).rawRepresentation))
        try await finish(c2)
        XCTAssertEqual(c2.terminationStatus, 0)
    }
}
final class DeskMigrationTests: XCTestCase {
    func testMovesTheOldFolder() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("desk-mig-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let old = root.appendingPathComponent("old"), new = root.appendingPathComponent("new")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        for name in ["relays.json", "keys.json", "pins.json", "transport.se", "enclave-mac-git.key", "SESign.icns", "other.txt"] {
            try Data(name.utf8).write(to: old.appendingPathComponent(name))
        }
        // The installer puts the icon in the new folder first.
        try fm.createDirectory(at: new, withIntermediateDirectories: true)
        try Data("new icon".utf8).write(to: new.appendingPathComponent("SESign.icns"))

        let log = DeskStore.migrate(from: old, to: new)
        XCTAssertEqual(log.count, 5, "\(log)")
        for name in ["relays.json", "keys.json", "pins.json", "transport.se", "enclave-mac-git.key"] {
            let path = new.appendingPathComponent(name).path
            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), name)
            XCTAssertEqual((try fm.attributesOfItem(atPath: path)[.posixPermissions] as? Int), 0o600)
        }
        XCTAssertEqual(try String(contentsOf: new.appendingPathComponent("SESign.icns"), encoding: .utf8), "new icon")
        XCTAssertEqual((try fm.attributesOfItem(atPath: new.path)[.posixPermissions] as? Int), 0o700)
        // A file the desk does not own stays, and so does the old folder.
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: old.path), ["other.txt"])

        // A second run with the new folder paired changes nothing.
        try Data("x".utf8).write(to: old.appendingPathComponent("keys.json"))
        XCTAssertEqual(DeskStore.migrate(from: old, to: new), [])
        XCTAssertEqual(try String(contentsOf: new.appendingPathComponent("keys.json"), encoding: .utf8), "keys.json")
    }
}

#endif
