#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import CryptoKit
import Foundation

/// Requests with invented keys, hosts and people. They go through the same checks as real ones, so
/// a sample card shows what the checks say. The keys come from fixed numbers and are worth nothing.
enum SampleRequest {
    static let relay = Relay(name: "build-vm", url: URL(string: "https://build-vm.example.com")!,
                             key: signer(1).publicKey.rawRepresentation.base64URL)
    static let objectID = "9f31c0a7d2b84e6f1a0c55d3e7b2904c8f6a1d02"
    static let author = "Ada Lovelace <ada@example.com>"
    private static let session = Data(repeating: 7, count: 32)

    private static func signer(_ n: UInt8) -> Curve25519.Signing.PrivateKey {
        try! .init(rawRepresentation: Data(repeating: n, count: 32))
    }

    /// The public key blob of a host, or of a program that gets a certificate.
    static func hostKey(_ n: UInt8) -> Data {
        var w = SSHWriter()
        w.string("ssh-ed25519")
        w.string(signer(n).publicKey.rawRepresentation)
        return w.data
    }

    static func fingerprint(_ n: UInt8) -> String { try! SSHPublicKey(blob: hostKey(n)).fingerprint }

    /// The key of this device that signs.
    private static let mine = SSHSignature.p256PublicKeyBlob(
        x963: try! P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 9, count: 32)).publicKey.x963Representation)

    static func request(_ key: String, _ data: Data) -> SignRequest {
        let now = Int(Sample.now.timeIntervalSince1970)
        return SignRequest(id: Data(repeating: 3, count: 16).base64URL, relay: relay.name, rk: relay.rk, state: "pending", created: now - 12,
                           expires: now + 48, key: key, publicKey: mine.base64EncodedString(), data: data.base64EncodedString())
    }

    static func review(_ r: SignRequest, pins: [String: String] = [:], info: [String: PinInfo] = [:]) -> Review {
        Checks.review(r, relay: relay, context: context(r, pins: pins, info: info))
    }

    static func context(_ r: SignRequest, pins: [String: String] = [:], info: [String: PinInfo] = [:]) -> CheckContext {
        CheckContext(keyBlobs: [r.key: mine], hostPins: pins, pinInfo: info, now: Sample.now)
    }

    // MARK: Login

    static func loginRequest(user: String = "deploy", service: String = "ssh-connection", command: String? = "ssh deploy@web-01", hostbound: Bool = true,
                             forwarded: Bool = false) -> SignRequest {
        var w = SSHWriter()
        w.string(session)
        w.byte(50)
        w.string(user)
        w.string(service)
        w.string(hostbound ? SSHLoginCheck.hostbound : "publickey")
        w.bool(true)
        w.string("ecdsa-sha2-nistp256")
        w.string(mine)
        if hostbound { w.string(hostKey(5)) }
        var sig = SSHWriter()
        sig.string("ssh-ed25519")
        sig.string(try! signer(5).signature(for: session))
        var r = request("login", w.data)
        r.binds = [.init(hostKey: hostKey(5).base64EncodedString(), sessionID: session.base64EncodedString(),
                         signature: sig.data.base64EncodedString(), forwarding: forwarded)]
        r.caller = .init(user: "ops", cmdline: command, cwd: "/home/ops", chain: ["ssh", "bash", "claude", "zsh"])
        return r
    }

    /// A login to the host with key 5. `host`: the owner's name for it. Nil: unknown.
    static func login(_ host: String? = "web-01", user: String = "deploy", service: String = "ssh-connection", command: String? = "ssh deploy@web-01",
                      hostbound: Bool = true, forwarded: Bool = false, named: Bool = true, change: (inout SignRequest) -> Void = { _ in }) -> Review {
        var r = loginRequest(user: user, service: service, command: command, hostbound: hostbound, forwarded: forwarded)
        change(&r)
        let info = PinInfo(trusted: Sample.now.addingTimeInterval(-3 * 86400), relay: relay.name, namedHostKey: named)
        return review(r, pins: host.map { [fingerprint(5): $0] } ?? [:], info: [fingerprint(5): info])
    }

    // MARK: Git

    /// The changes of a commit of the samples: a file that changed, and a new one.
    private static let usual = SampleChange(old: ["Sources/PodTimer.swift": .file(1), "README.md": .file(1)],
                                            new: ["Sources/PodTimer.swift": .file(2), "README.md": .file(1), "Tests/PodTimerTests.swift": .file(3)])

    static func commitText(_ message: String, author: String = author, committer: String? = nil, parents: Int = 1, extra: String = "",
                           change: SampleChange? = nil) -> String {
        let date = "1800006000 +0000", change = change ?? usual
        let first = parents > 0 ? change.parent.map { "parent \($0)\n" } ?? "" : ""
        return "tree \(change.tree)\n" + first + String(repeating: "parent \(objectID)\n", count: max(0, parents - 1))
            + "author \(author) \(date)\ncommitter \(committer ?? author) \(date)\n\(extra)\n\(message)\n"
    }

    static func tagText(_ name: String, _ message: String, type: String = "commit") -> String {
        "object \(objectID)\ntype \(type)\ntag \(name)\ntagger \(author) 1800006000 +0000\n\n\(message)\n"
    }

    static func gitRequest(_ payload: String, namespace: String = "git", hash: String = "sha512") -> SignRequest {
        let p = Data(payload.utf8)
        var w = SSHWriter()
        w.string(namespace)
        w.string("")
        w.string(hash)
        w.string(Data(SHA512.hash(data: p)))
        var r = request("git", Data("SSHSIG".utf8) + w.data)
        r.payload = p.base64EncodedString()
        if payload.hasPrefix("tree \(usual.tree)\n") { r.objects = usual.objects }
        r.remote = "git@github.com:example/widgets.git"
        r.caller = .init(user: "ops", cmdline: "git commit -S", cwd: "/home/ops/widgets", chain: ["agent-sign-git", "git", "bash", "claude", "zsh"])
        return r
    }

    static func git(_ payload: String, change: (inout SignRequest) -> Void = { _ in }) -> Review {
        var r = gitRequest(payload)
        change(&r)
        return review(r)
    }

    static func commit(_ message: String = "Fix the pod timer drift", change: (inout SignRequest) -> Void = { _ in }) -> Review {
        git(commitText(message), change: change)
    }

    /// A commit with these changes. `parents`: 0 for a first commit.
    static func commit(_ change: SampleChange, _ message: String = GitCardSamples.message, parents: Int = 1) -> Review {
        git(commitText(message, parents: parents, change: change)) { $0.objects = change.objects }
    }

    // MARK: SSH access

    static func access(_ key: String = "ssh-ca", change: (inout SignRequest) -> Void = { _ in }) -> Review {
        var r = request(key, hostKey(6))
        r.caller = .init(user: "ops", cmdline: "agent-sign-unlock", cwd: "/home/ops", chain: ["agent-sign-unlo", "bash", "claude", "zsh"])
        change(&r)
        return review(r)
    }
}
#endif
