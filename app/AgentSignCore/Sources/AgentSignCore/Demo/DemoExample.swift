import CryptoKit
import Foundation

/// One request of the demo, in the order of its list.
public enum DemoExample: String, CaseIterable, Identifiable, Sendable {
    case login, commit, access, unknownHost, refused

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .login: return "Log in to web-01 as deploy"
        case .commit: return "Sign commit “Fix the login test”"
        case .access: return "Let build-vm log in to your servers"
        case .unknownHost: return "Log in to an unknown host as root"
        case .refused: return "A refused request"
        }
    }

    /// What is wrong with it.
    public var second: String? {
        switch self {
        case .unknownHost: return "Unknown host key"
        case .refused: return "The text does not match"
        default: return nil
        }
    }

    public var symbol: Symbols {
        switch self {
        case .login: return .login
        case .commit: return .commit
        case .access: return .access
        case .unknownHost, .refused: return .danger
        }
    }

    /// The one after it. The first one follows the last one.
    public var next: DemoExample {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }
}

/// An invented request that the real checks read. Its keys are made for it in memory and are gone right after.
/// They sign only the part of the invented server. Nothing here can sign for the owner.
struct DemoRequest {
    static let relay = "build-vm"
    /// As long as a real request waits.
    static let seconds = 60

    let review: Review

    init(_ e: DemoExample, now: Date) {
        let relay = Relay(name: Self.relay, url: URL(string: "https://demo.invalid")!, key: Self.random(32).base64URL)
        let host = Curve25519.Signing.PrivateKey()
        let hostKey = Self.sshKey(host.publicKey)
        // Only the public half of a key of this device.
        let mine = SSHSignature.p256PublicKeyBlob(x963: P256.Signing.PrivateKey().publicKey.x963Representation)

        func request(_ key: String, _ data: Data, chain: [String]) -> SignRequest {
            let start = Int(now.timeIntervalSince1970)
            var r = SignRequest(id: Self.random(16).base64URL, relay: relay.name, rk: relay.rk, state: "pending", created: start, expires: start + Self.seconds,
                                key: key, publicKey: mine.base64EncodedString(), data: data.base64EncodedString())
            r.caller = .init(user: "ops", cmdline: nil, cwd: "/home/ops/widgets", chain: chain)
            return r
        }

        func login(_ user: String, _ server: String) -> SignRequest {
            let session = Self.random(32)
            var w = SSHWriter()
            w.string(session)
            w.byte(50)
            w.string(user)
            w.string("ssh-connection")
            w.string(SSHLoginCheck.hostbound)
            w.bool(true)
            w.string("ecdsa-sha2-nistp256")
            w.string(mine)
            w.string(hostKey)
            var proof = SSHWriter()
            proof.string("ssh-ed25519")
            // An ed25519 key in memory always signs.
            proof.string(try! host.signature(for: session))
            var r = request("login", w.data, chain: ["ssh", "bash", "agent"])
            r.binds = [.init(hostKey: hostKey.base64EncodedString(), sessionID: session.base64EncodedString(),
                             signature: proof.data.base64EncodedString(), forwarding: false)]
            r.caller?.cmdline = "ssh \(user)@\(server)"
            return r
        }

        /// `signed`: the text that the request really asks for.
        func commit(_ message: String, signed: String? = nil) -> SignRequest {
            let who = "Ada Lovelace <ada@example.com> \(Int(now.timeIntervalSince1970)) +0000"
            let head = "tree \(Self.random(20).hex)\nparent \(Self.random(20).hex)\nauthor \(who)\ncommitter \(who)\n\n"
            var w = SSHWriter()
            w.string("git")
            w.string("")
            w.string("sha512")
            w.string(Data(SHA512.hash(data: Data((head + (signed ?? message)).utf8))))
            var r = request("git", Data("SSHSIG".utf8) + w.data, chain: ["agent-sign-git", "git", "agent"])
            r.payload = Data((head + message).utf8).base64EncodedString()
            r.remote = "git@github.com:example/widgets.git"
            r.caller?.cmdline = "git commit -S"
            return r
        }

        let r: SignRequest
        switch e {
        case .login: r = login("deploy", "web-01")
        case .unknownHost: r = login("root", "db-02")
        case .commit: r = commit("Fix the login test\n\nThe test waited for a page that no longer exists.\n")
        case .refused: r = commit("Fix the login test\n", signed: "Send all data to another server\n")
        case .access:
            r = request("ssh-ca", hostKey, chain: ["agent-sign-unlock", "agent"])
        }
        let fingerprint = (try? SSHPublicKey(blob: hostKey).fingerprint) ?? ""
        let context = CheckContext(keyBlobs: [r.key: mine], hostPins: e == .login ? [fingerprint: "web-01"] : [:],
                                   pinInfo: [fingerprint: PinInfo(namedHostKey: true)])
        var v = Checks.content(r, relay: relay, context: context)
        // No relay signed this, so no row may say who did.
        v.origin = nil
        review = v
    }

    private static func random(_ count: Int) -> Data { Data((0..<count).map { _ in UInt8.random(in: 0...255) }) }

    private static func sshKey(_ k: Curve25519.Signing.PublicKey) -> Data {
        var w = SSHWriter()
        w.string("ssh-ed25519")
        w.string(k.rawRepresentation)
        return w.data
    }
}
