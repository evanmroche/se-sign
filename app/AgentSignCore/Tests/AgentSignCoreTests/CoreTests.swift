import CryptoKit
import Foundation
import Security
import XCTest
@testable import AgentSignCore

/// Builds requests the way OpenSSH and the relay do, with software keys in place of the
/// Secure Enclave, then checks that the app accepts the good ones and refuses the tampered ones.
final class CoreTests: XCTestCase {
    let phoneLogin = P256.Signing.PrivateKey()
    let phoneGit = P256.Signing.PrivateKey()
    let relayKey = Curve25519.Signing.PrivateKey()
    let hostKey = Curve25519.Signing.PrivateKey()
    /// The form of ID that a relay makes: 16 bytes as base64url.
    static let requestID = Data(repeating: 0xAB, count: 16).base64URL

    var loginBlob: Data { SSHSignature.p256PublicKeyBlob(x963: phoneLogin.publicKey.x963Representation) }
    var gitBlob: Data { SSHSignature.p256PublicKeyBlob(x963: phoneGit.publicKey.x963Representation) }
    var relay: Relay { Relay(name: "build-vm", url: URL(string: "https://signer.example.com")!,
                             key: relayKey.publicKey.rawRepresentation.base64URL) }

    var hostBlob: Data {
        var w = SSHWriter()
        w.string("ssh-ed25519")
        w.string(hostKey.publicKey.rawRepresentation)
        return w.data
    }

    func context(pins: [String: String] = [:]) -> CheckContext {
        CheckContext(keyBlobs: ["login": loginBlob, "git": gitBlob], hostPins: pins,
                     now: Date(timeIntervalSince1970: 1_000))
    }

    // MARK: Builders

    func userAuth(session: Data, user: String = "root", key: Data? = nil, alg: String = "ecdsa-sha2-nistp256",
                  hostbound: Data? = nil) -> Data {
        var w = SSHWriter()
        w.string(session)
        w.byte(50)
        w.string(user)
        w.string("ssh-connection")
        w.string(hostbound == nil ? "publickey" : "publickey-hostbound-v00@openssh.com")
        w.bool(true)
        w.string(alg)
        w.string(key ?? loginBlob)
        if let hostbound { w.string(hostbound) }
        return w.data
    }

    // OpenSSH 8.9+ clients sign this form (found with OpenSSH 9.6p1).
    func testHostboundLoginApprovable() {
        let s = Data(repeating: 5, count: 32)
        let r = request(key: "login", data: userAuth(session: s, hostbound: hostBlob), publicKey: loginBlob, binds: [bind(session: s)])
        XCTAssertEqual(Checks.review(r, relay: relay, context: context()).status, .approvable)
    }

    func testHostboundWithAnotherHostKeyIsRefused() {
        let s = Data(repeating: 6, count: 32)
        var other = SSHWriter()
        other.string("ssh-ed25519")
        other.string(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        let r = request(key: "login", data: userAuth(session: s, hostbound: other.data), publicKey: loginBlob, binds: [bind(session: s)])
        XCTAssertEqual(Checks.review(r, relay: relay, context: context()).status, .refused("Login names another host key"))
    }

    func bind(session: Data, signer: Curve25519.Signing.PrivateKey? = nil, forwarding: Bool = false) -> SignRequest.Bind {
        var sig = SSHWriter()
        sig.string("ssh-ed25519")
        sig.string(try! (signer ?? hostKey).signature(for: session))
        return .init(hostKey: hostBlob.base64EncodedString(), sessionID: session.base64EncodedString(),
                     signature: sig.data.base64EncodedString(), forwarding: forwarding)
    }

    func request(key: String, data: Data, publicKey: Data, binds: [SignRequest.Bind] = [], payload: Data? = nil,
                 remote: String? = nil, state: String = "pending", expires: Int = 2_000) -> SignRequest {
        SignRequest(id: Self.requestID, relay: "build-vm", rk: relay.rk, state: state, created: 900, expires: expires,
                    key: key, publicKey: publicKey.base64EncodedString(), data: data.base64EncodedString(), flags: 0,
                    caller: .init(uid: 1001, user: "dev", pid: 42, exe: "/usr/bin/ssh", cmdline: "ssh server",
                                  cwd: "/home/dev/project", chain: ["ssh", "bash", "claude"]),
                    binds: binds, payload: payload?.base64EncodedString(), result: nil, remote: remote)
    }

    func sshsig(namespace: String = "git", hash: Data, alg: String = "sha512") -> Data {
        var w = SSHWriter()
        w.string(namespace)
        w.string("")
        w.string(alg)
        w.string(hash)
        return Data("SSHSIG".utf8) + w.data
    }

    let commit = Data("""
    tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904
    parent 96fd32cd826840a4db71b868354fdf02cadea3d8
    author Alex Doe <alex@example.com> 1797465600 -0800
    committer Alex Doe <alex@example.com> 1797465600 -0800

    Add the relay

    It serves the agent socket.

    """.utf8)

    // MARK: Wire

    func testWireRoundTrip() throws {
        var w = SSHWriter()
        w.uint32(7)
        w.string("hello")
        w.mpint(Data([0x80, 1]))
        w.bool(true)
        var r = SSHReader(w.data)
        XCTAssertEqual(try r.uint32(), 7)
        XCTAssertEqual(try r.text(), "hello")
        XCTAssertEqual(try r.mpint(), Data([0x80, 1]))
        XCTAssertEqual(try r.bool(), true)
        XCTAssertTrue(r.atEnd)
        XCTAssertThrowsError(try r.byte())
    }

    func testShortStringIsRefused() {
        var r = SSHReader(Data([0, 0, 0, 9, 1, 2]))
        XCTAssertThrowsError(try r.string())
    }

    // MARK: Signatures

    func testECDSABlobVerifies() throws {
        let data = Data("sign me".utf8)
        let der = try phoneLogin.signature(for: data).derRepresentation
        let blob = try SSHSignature.ecdsaP256Blob(der: der)
        let pk = try SSHPublicKey(blob: loginBlob)
        XCTAssertTrue(pk.verify(signatureBlob: blob, over: data))
        XCTAssertFalse(pk.verify(signatureBlob: blob, over: Data("other".utf8)))
    }

    func testP384Verifies() throws {
        let k = P384.Signing.PrivateKey()
        var kb = SSHWriter()
        kb.string("ecdsa-sha2-nistp384")
        kb.string("nistp384")
        kb.string(k.publicKey.x963Representation)
        let raw = try k.signature(for: Data("x".utf8)).rawRepresentation
        var inner = SSHWriter()
        inner.mpint(raw.prefix(48))
        inner.mpint(raw.suffix(48))
        var sb = SSHWriter()
        sb.string("ecdsa-sha2-nistp384")
        sb.string(inner.data)
        XCTAssertTrue(try SSHPublicKey(blob: kb.data).verify(signatureBlob: sb.data, over: Data("x".utf8)))
    }

    func testRSAVerifiesSHA256AndRefusesSHA1() throws {
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
        let priv = SecKeyCreateRandomKey(attrs as CFDictionary, nil)!
        let der = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(priv)!, nil)! as Data
        // PKCS#1 RSAPublicKey: SEQUENCE { INTEGER n, INTEGER e }.
        func readInt(_ d: Data, _ i: inout Int) -> Data {
            precondition(d[i] == 0x02); i += 1
            var len = Int(d[i]); i += 1
            if len & 0x80 != 0 { let n = len & 0x7f; len = 0; for _ in 0..<n { len = len << 8 | Int(d[i]); i += 1 } }
            defer { i += len }
            return d.subdata(in: i..<i + len)
        }
        var i = 1
        if der[i] & 0x80 != 0 { i += 1 + Int(der[i] & 0x7f) } else { i += 1 }
        let n = readInt(der, &i), e = readInt(der, &i)
        var kb = SSHWriter()
        kb.string("ssh-rsa")
        kb.mpint(e)
        kb.mpint(n)
        let pk = try SSHPublicKey(blob: kb.data)
        let msg = Data("session".utf8)
        let sig = SecKeyCreateSignature(priv, .rsaSignatureMessagePKCS1v15SHA256, msg as CFData, nil)! as Data
        var sb = SSHWriter()
        sb.string("rsa-sha2-256")
        sb.string(sig)
        XCTAssertTrue(pk.verify(signatureBlob: sb.data, over: msg))
        var sha1 = SSHWriter()
        sha1.string("ssh-rsa")
        sha1.string(sig)
        XCTAssertFalse(pk.verify(signatureBlob: sha1.data, over: msg))
    }

    func testFingerprintMatchesOpenSSHFormat() throws {
        let pk = try SSHPublicKey(blob: hostBlob)
        XCTAssertTrue(pk.fingerprint.hasPrefix("SHA256:"))
        XCTAssertFalse(pk.fingerprint.contains("="))
        XCTAssertEqual(try SSHPublicKey(line: pk.line(comment: "c")), pk)
    }

    // MARK: Login checks

    func testLoginApprovableWithPinnedHost() throws {
        let session = Data(SHA256.hash(data: Data("s".utf8)))
        let fp = try SSHPublicKey(blob: hostBlob).fingerprint
        let r = request(key: "login", data: userAuth(session: session), publicKey: loginBlob, binds: [bind(session: session)])
        let v = Checks.review(r, relay: relay, context: context(pins: [fp: "server"]))
        XCTAssertEqual(v.status, .approvable)
        XCTAssertEqual(v.title, "root@server")
        XCTAssertNil(v.unknownHostKey)
        XCTAssertTrue(v.rows.contains { $0.label == "Caller" && $0.style == .vmSays })
        // A trusted host shows no fingerprint. The account has its own row: the title can be cut.
        XCTAssertFalse(v.rows.contains { $0.label == "Host key" })
        XCTAssertEqual(v.rows.first { $0.label == "User" }?.value, "root")
    }

    func testLoginUnknownHostIsRedButApprovable() {
        let session = Data(repeating: 7, count: 32)
        let r = request(key: "login", data: userAuth(session: session), publicKey: loginBlob, binds: [bind(session: session)])
        let v = Checks.review(r, relay: relay, context: context())
        XCTAssertEqual(v.status, .approvable)
        XCTAssertNotNil(v.unknownHostKey)
        XCTAssertTrue(v.rows.contains { $0.style == .danger })
    }

    func testLoginRefusals() {
        let s = Data(repeating: 1, count: 32)
        let other = Data(repeating: 2, count: 32)
        let cases: [(String, SignRequest)] = [
            ("no bind", request(key: "login", data: userAuth(session: s), publicKey: loginBlob)),
            ("bind for another session", request(key: "login", data: userAuth(session: s), publicKey: loginBlob,
                                                 binds: [bind(session: other)])),
            ("bad host signature", request(key: "login", data: userAuth(session: s), publicKey: loginBlob,
                                           binds: [{ var b = bind(session: s, signer: Curve25519.Signing.PrivateKey()); b.sessionID = s.base64EncodedString(); return b }()])),
            ("login with the git key", request(key: "login", data: userAuth(session: s, key: gitBlob), publicKey: loginBlob,
                                               binds: [bind(session: s)])),
            ("asks the git key", request(key: "login", data: userAuth(session: s), publicKey: gitBlob, binds: [bind(session: s)])),
            ("not user auth", request(key: "login", data: Data("hello".utf8), publicKey: loginBlob, binds: [bind(session: s)])),
            ("trailing bytes", request(key: "login", data: userAuth(session: s) + Data([0]), publicKey: loginBlob,
                                       binds: [bind(session: s)])),
            ("unknown key kind", request(key: "other", data: userAuth(session: s), publicKey: loginBlob)),
        ]
        for (name, r) in cases {
            if case .refused = Checks.review(r, relay: relay, context: context()).status { continue }
            XCTFail("\(name) was not refused")
        }
    }

    func testForwardedBindWarns() {
        let s = Data(repeating: 3, count: 32)
        let r = request(key: "login", data: userAuth(session: s), publicKey: loginBlob,
                        binds: [bind(session: Data(repeating: 9, count: 32), forwarding: true), bind(session: s)])
        let v = Checks.review(r, relay: relay, context: context())
        XCTAssertEqual(v.status, .approvable)
        XCTAssertTrue(v.rows.contains { $0.value == "Through a forwarded agent" && $0.style == .danger })
    }

    func testExpiredAndAnsweredAreNotApprovable() {
        let s = Data(repeating: 4, count: 32)
        let expired = request(key: "login", data: userAuth(session: s), publicKey: loginBlob, binds: [bind(session: s)], expires: 999)
        XCTAssertEqual(Checks.review(expired, relay: relay, context: context()).status, .finished("Expired"))
        let done = request(key: "login", data: userAuth(session: s), publicKey: loginBlob, binds: [bind(session: s)], state: "approved")
        XCTAssertEqual(Checks.review(done, relay: relay, context: context()).status, .finished("Approved"))
    }

    // MARK: Git checks

    func testGitApprovableShowsCommit() {
        let r = request(key: "git", data: sshsig(hash: Data(SHA512.hash(data: commit))), publicKey: gitBlob, payload: commit)
        let v = Checks.review(r, relay: relay, context: context())
        XCTAssertEqual(v.status, .approvable)
        XCTAssertEqual(v.title, "Add the relay")
        XCTAssertEqual(v.body, ["It serves the agent socket."])
        XCTAssertTrue(v.rows.contains { $0.label == "Repo" && $0.style == .vmSays })
        // Hashes, the relay, and the caller's pid are left off the card.
        XCTAssertFalse(v.rows.contains { ["Tree", "Parent", "Relay"].contains($0.label) })
        XCTAssertFalse(v.rows.contains { $0.value.contains("pid ") })
    }

    func testGitShowsRemoteAsRepo() {
        let r = request(key: "git", data: sshsig(hash: Data(SHA512.hash(data: commit))), publicKey: gitBlob, payload: commit,
                        remote: "git@github.com:evanmroche/pve.git")
        let v = Checks.review(r, relay: relay, context: context())
        XCTAssertEqual(v.status, .approvable)
        XCTAssertEqual(v.rows.first { $0.label == "Repo" }, .init("arrow.triangle.branch", "Repo", "github.com/evanmroche/pve", .vmSays))
        XCTAssertEqual(v.rows.first { $0.label == "Folder" }, .init("folder.fill", "Folder", "/home/dev/project", .vmSays))
        // The folder waits for "Show details".
        XCTAssertFalse(v.visibleRows(showDetails: false).contains { $0.label == "Folder" })
        XCTAssertTrue(v.visibleRows(showDetails: false).contains { $0.label == "Repo" })
        XCTAssertTrue(v.hasDetails)
    }

    /// A remote the card cannot show safely falls back to the folder, as before.
    func testGitBadRemoteShowsFolder() {
        for bad in ["", "   ", "https://github.com/\u{202E}evil", "https://github.com/a\nb", String(repeating: "a", count: 600)] {
            let r = request(key: "git", data: sshsig(hash: Data(SHA512.hash(data: commit))), publicKey: gitBlob, payload: commit,
                            remote: bad)
            let v = Checks.review(r, relay: relay, context: context())
            XCTAssertEqual(v.status, .approvable)
            XCTAssertEqual(v.rows.first { $0.label == "Repo" }?.value, "/home/dev/project", "\(bad.debugDescription)")
            XCTAssertFalse(v.rows.contains { $0.label == "Folder" })
        }
    }

    func testGitRemoteDisplay() {
        let cases: [(String, String)] = [
            ("git@github.com:evanmroche/pve.git", "github.com/evanmroche/pve"),
            ("https://github.com/evanmroche/pve", "github.com/evanmroche/pve"),
            ("https://github.com/evanmroche/pve.git/", "github.com/evanmroche/pve"),
            ("https://x-access-token:secret@GitHub.com/acme/w.git?x=1#y", "github.com/acme/w"),
            ("ssh://git@github.com:22/acme/w.git", "github.com/acme/w"),
            ("ssh://git@host.example:2222/a/b.git", "host.example:2222/a/b"),
            ("https://git.example:8443/a/b", "git.example:8443/a/b"),
            ("git://git.example/a.git", "git.example/a"),
            ("host:/srv/git/w.git", "host/srv/git/w"),
            ("file:///srv/git/w.git", "/srv/git/w"),
            ("/srv/git/w.git", "/srv/git/w"),
            ("../sibling", "../sibling"),
        ]
        for (raw, want) in cases {
            XCTAssertEqual(GitRemote.display(raw), want, raw)
        }
        XCTAssertNil(GitRemote.display(""))
        XCTAssertNil(GitRemote.display("https://a\u{200B}b/c"))
    }

    func testRequestDecodesRemote() throws {
        let json = #"{"id":"a","relay":"r","rk":"k","state":"pending","created":1,"expires":2,"key":"git","public_key":"","data":"","remote":"https://github.com/a/b"}"#
        XCTAssertEqual(try JSONDecoder().decode(SignRequest.self, from: Data(json.utf8)).remote, "https://github.com/a/b")
    }

    func testGitRefusals() {
        let good = Data(SHA512.hash(data: commit))
        let tampered = commit + Data("x".utf8)
        let cases: [(String, SignRequest)] = [
            ("payload does not match", request(key: "git", data: sshsig(hash: good), publicKey: gitBlob, payload: tampered)),
            ("no payload", request(key: "git", data: sshsig(hash: good), publicKey: gitBlob)),
            ("wrong namespace", request(key: "git", data: sshsig(namespace: "file", hash: good), publicKey: gitBlob, payload: commit)),
            ("sha256", request(key: "git", data: sshsig(hash: Data(SHA256.hash(data: commit)), alg: "sha256"), publicKey: gitBlob, payload: commit)),
            ("not sshsig", request(key: "git", data: Data("SSHSIX".utf8) + sshsig(hash: good).dropFirst(6), publicKey: gitBlob, payload: commit)),
            ("login key for git", request(key: "git", data: sshsig(hash: good), publicKey: loginBlob, payload: commit)),
            ("not a git object", request(key: "git", data: sshsig(hash: Data(SHA512.hash(data: Data("hi".utf8)))), publicKey: gitBlob,
                                         payload: Data("hi".utf8))),
        ]
        for (name, r) in cases {
            if case .refused = Checks.review(r, relay: relay, context: context()).status { continue }
            XCTFail("\(name) was not refused")
        }
    }

    func testRelayMismatchIsRefused() {
        var r = request(key: "git", data: sshsig(hash: Data(SHA512.hash(data: commit))), publicKey: gitBlob, payload: commit)
        r.rk = "0000000000000000"
        if case .refused = Checks.review(r, relay: relay, context: context()).status { return }
        XCTFail("a request from another relay was not refused")
    }

    // MARK: Relay signatures and phone auth

    func testRelaySignature() throws {
        let body = Data(#"{"requests":[]}"#.utf8)
        let sig = try relayKey.signature(for: Data("agent-sign-relay-v1\n/v1/requests\n".utf8) + body).base64EncodedString()
        XCTAssertTrue(SignedResponse(path: "/v1/requests", body: body, signature: sig).verify(with: relay))
        XCTAssertFalse(SignedResponse(path: "/v1/requests/x", body: body, signature: sig).verify(with: relay))
        XCTAssertFalse(SignedResponse(path: "/v1/requests", body: body + Data(" ".utf8), signature: sig).verify(with: relay))
        let other = Relay(name: "x", url: relay.url, key: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64URL)
        XCTAssertFalse(SignedResponse(path: "/v1/requests", body: body, signature: sig).verify(with: other))
    }

    func testPhoneAuthMessage() {
        let m = RelayClient.phoneAuthMessage(rk: "0011223344556677", method: "GET", path: "/v1/requests", time: 1700000000,
                                             nonce: "n", version: "1.4.0+dev", body: Data())
        XCTAssertEqual(String(data: m, encoding: .utf8),
                       "agent-sign-phone-v1\n0011223344556677\nGET\n/v1/requests\n1700000000\nn\n1.4.0+dev\ne3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    func testReleaseVersion() throws {
        let commit = FakeRelay.commit
        for ok in ["1.4.0+\(commit)", "1.4.0+dev", "2.0.0-beta.1+dev"] {
            let v = try XCTUnwrap(ReleaseVersion(ok), ok)
            XCTAssertEqual(v.text, ok)
            XCTAssertEqual(try JSONDecoder().decode([ReleaseVersion].self, from: JSONEncoder().encode([v])), [v])
        }
        XCTAssertEqual(ReleaseVersion("1.4.0+\(commit)")?.release, "1.4.0")
        XCTAssertEqual(ReleaseVersion("1.4.0+\(commit)")?.commit, commit)
        let dev = try XCTUnwrap(ReleaseVersion("1.4.0+dev"))
        XCTAssertNil(dev.commit)
        for bad in ["", "1.4.0", "1.4.0+", "+dev", "1.4.0+\(commit.dropLast())", "1.4.0+\(commit)0", "1.4.0+\(String(repeating: "A", count: 40))",
                    "1.4.0+x+dev", "1.4 0+dev", "1.4.0\n+dev", "1.4.0+dev\n", "1.4.0é+dev", String(repeating: "1", count: 77) + "+dev"] {
            XCTAssertNil(ReleaseVersion(bad), bad)
        }
        XCTAssertThrowsError(try JSONDecoder().decode([ReleaseVersion].self, from: Data(#"["1.4.0"]"#.utf8)))
    }

    /// The app never sends a version that the relay refuses.
    func testReleaseVersionOfTheApp() {
        func text(_ release: String?, _ commit: String?) -> String {
            var info: [String: Any] = [:]
            info["CFBundleShortVersionString"] = release
            info["AgentSignCommit"] = commit
            return ReleaseVersion(info: info).text
        }
        XCTAssertEqual(text("1.4.0", FakeRelay.commit), "1.4.0+\(FakeRelay.commit)")
        for c in ["dev", "0", "", "abc1234", nil] { XCTAssertEqual(text("1.4.0", c), "1.4.0+dev") }
        XCTAssertEqual(text("1.4 beta", FakeRelay.commit), "0.0.0+dev")
        XCTAssertEqual(text(nil, nil), "0.0.0+dev")
    }

    func testPathSafe() {
        XCTAssertEqual(RelayClient.pathSafe("Ab-_9"), "Ab-_9")
        XCTAssertEqual(RelayClient.pathSafe("../pair"), "invalid")
    }

    func testRKIsFirst8BytesOfSHA256() {
        let k = relayKey.publicKey.rawRepresentation
        XCTAssertEqual(relay.rk, Data(SHA256.hash(data: k).prefix(8)).hex)
        XCTAssertEqual(relay.rk.count, 16)
    }

    // MARK: Pairing link

    func testPairingLink() throws {
        let key = relayKey.publicKey.rawRepresentation.base64URL
        let code = Data(repeating: 5, count: 16).base64URL
        let l = try PairingLink("agentsign://pair?v=1&name=build-vm&url=https://signer.example.com&key=\(key)&code=\(code)")
        XCTAssertEqual(l.name, "build-vm")
        XCTAssertEqual(l.relay.rk, relay.rk)
        XCTAssertThrowsError(try PairingLink("agentsign://pair?v=1&name=x&url=http://a.b&key=\(key)&code=\(code)"))
        XCTAssertThrowsError(try PairingLink("agentsign://pair?v=1&name=x&url=https://a.b&key=AAAA&code=\(code)"))
        XCTAssertThrowsError(try PairingLink("https://pair?v=1"))
    }

    func testRequestJSONMatchesDesign() throws {
        let json = #"""
        {"id":"abc","relay":"build-vm","rk":"0011223344556677","state":"pending","created":1,"expires":61,
         "key":"login","public_key":"AAAA","data":"AAAA","flags":0,
         "caller":{"uid":1001,"user":"dev","pid":4123,"exe":"/usr/bin/ssh","cmdline":"ssh server","cwd":"/home/dev","chain":["ssh"]},
         "binds":[{"host_key":"AAAA","session_id":"AAAA","signature":"AAAA","forwarding":false}],
         "payload":null,"result":null}
        """#
        let r = try JSONDecoder().decode(SignRequest.self, from: Data(json.utf8))
        XCTAssertEqual(r.binds?.first?.forwarding, false)
        XCTAssertEqual(r.caller?.chain, ["ssh"])
        XCTAssertEqual(r.publicKey, "AAAA")
    }
}

/// The method registry: every signing key has a check, and an unknown method refuses.
final class RegistryTests: XCTestCase {
    func testEverySigningKeyHasACheck() {
        // The default keys, and keys the owner made (any valid name gets the check for its kind).
        let made = ["login-work", "git-oss", "ssh-ca-lab"].compactMap { PhoneKey(name: $0) }
        XCTAssertEqual(made.count, 3)
        for k in PhoneKey.defaults + made {
            XCTAssertNotNil(Checks.check(for: k.name!), "\(k) has no RequestCheck")
        }
        XCTAssertEqual(Set(Checks.all.map(\.keyName)).count, Checks.all.count, "two checks share a key name")
    }

    func testKeyWithNoMethodRefuses() {
        let relayKey = Curve25519.Signing.PrivateKey()
        let relay = Relay(name: "r", url: URL(string: "https://r.example")!, key: relayKey.publicKey.rawRepresentation.base64URL)
        let blob = Data([1, 2, 3])
        let r = SignRequest(id: CoreTests.requestID, relay: "r", rk: relay.rk, state: "pending", created: 0, expires: .max, key: "other",
                            publicKey: blob.base64EncodedString(), data: Data("x".utf8).base64EncodedString(),
                            flags: nil, caller: nil, binds: nil, payload: nil, result: nil)
        let v = Checks.review(r, relay: relay, context: CheckContext(keyBlobs: ["other": blob], hostPins: [:]))
        XCTAssertEqual(v.status, .refused("Unknown key"))
    }
}

/// Method ssh-ca: the certificate the phone builds must be one OpenSSH reads.
final class CertificateTests: XCTestCase {
    let ca = P256.Signing.PrivateKey()
    var caBlob: Data { SSHSignature.p256PublicKeyBlob(x963: ca.publicKey.x963Representation) }

    func subjectEd25519() -> Data {
        var w = SSHWriter()
        w.string("ssh-ed25519")
        w.string(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)
        return w.data
    }

    func build(subject: Data, until: UInt64 = 2_000_000_000) throws -> (cert: Data, tbsLength: Int) {
        var tbsLen = 0
        let f = SSHCertificate.Fields(subject: subject, caKey: caBlob, serial: 42, keyID: "agent-sign build-vm req=abc until=\(until)",
                                      principal: "agent-sign-build-vm", validAfter: 1_700_000_000, validBefore: until)
        let cert = try SSHCertificate.build(f) { tbs in
            tbsLen = tbs.count
            return SSHSignature.ecdsaP256Blob(raw: try self.ca.signature(for: tbs).rawRepresentation)
        }
        return (cert, tbsLen)
    }

    func testCertificateSignatureVerifies() throws {
        let (cert, n) = try build(subject: subjectEd25519())
        var r = SSHReader(cert.suffix(from: n))
        let sig = try r.string()
        XCTAssertTrue(try SSHPublicKey(blob: caBlob).verify(signatureBlob: sig, over: cert.prefix(n)))
    }

    #if !os(iOS) // iOS starts no processes
    func testSSHKeygenReadsTheCertificate() throws {
        for subject in [subjectEd25519(), SSHSignature.p256PublicKeyBlob(x963: P256.Signing.PrivateKey().publicKey.x963Representation)] {
            let (cert, _) = try build(subject: subject)
            var t = SSHReader(cert)
            let type = try t.text()
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("agent-sign-cert-\(UUID().uuidString).pub")
            try "\(type) \(cert.base64EncodedString()) test\n".write(to: file, atomically: true, encoding: .utf8)
            defer { try? FileManager.default.removeItem(at: file) }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            p.arguments = ["-L", "-f", file.path]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            try p.run()
            p.waitForEnd()
            let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTAssertEqual(p.terminationStatus, 0, text)
            XCTAssertTrue(text.contains("user certificate"), text)
            XCTAssertTrue(text.contains("agent-sign-build-vm"), text)
            XCTAssertTrue(text.contains("permit-pty"), text)
            XCTAssertTrue(text.contains("Serial: 42"), text)
            XCTAssertTrue(text.contains("req=abc until=2000000000"), text)
        }
    }
    #endif

    func testCertCheck() {
        let relayKey = Curve25519.Signing.PrivateKey()
        let relay = Relay(name: "build-vm", url: URL(string: "https://r.example")!, key: relayKey.publicKey.rawRepresentation.base64URL)
        func review(_ data: Data) -> Review {
            let r = SignRequest(id: CoreTests.requestID, relay: relay.name, rk: relay.rk, state: "pending", created: 0, expires: .max, key: "ssh-ca",
                                publicKey: caBlob.base64EncodedString(), data: data.base64EncodedString(), flags: nil,
                                caller: nil, binds: nil, payload: nil, result: nil)
            return Checks.review(r, relay: relay, context: CheckContext(keyBlobs: ["ssh-ca": caBlob], hostPins: [:]))
        }
        let ok = review(subjectEd25519())
        XCTAssertEqual(ok.status, .approvable)
        XCTAssertEqual(ok.durations, [900, 3600, 14400, 28800])
        XCTAssertEqual(ok.title, "SSH access for build-vm")
        XCTAssertEqual(Review.durationLabel(900), "15 min")
        XCTAssertEqual(SSHCertCheck(keyName: "yk-ca").durations.first, SSHCertCheck.oneTime)
        XCTAssertEqual(Review.durationLabel(SSHCertCheck.oneTime), "One time")
        if case .refused = review(Data("junk".utf8)).status {} else { XCTFail("junk was not refused") }
        // A certificate must never be certified again.
        let (cert, _) = try! build(subject: subjectEd25519())
        if case .refused = review(cert).status {} else { XCTFail("a certificate was accepted as a key") }
    }
}

final class DestinationTests: XCTestCase {
    func testDestination() {
        let d = SSHLoginCheck.destination
        XCTAssertEqual(d("ssh server"), "server")
        XCTAssertEqual(d("/usr/bin/ssh -F /etc/ssh/ssh_config -o IdentitiesOnly=yes -o ControlPath=none server echo hi"), "server")
        XCTAssertEqual(d("ssh -o BatchMode=yes root@192.0.2.1 true"), "192.0.2.1")
        XCTAssertEqual(d("ssh -At -p 2222 csadmin@pod-03"), "pod-03")
        XCTAssertEqual(d("ssh ssh://root@server.example.com:22"), "server.example.com")
        XCTAssertNil(d("git push"))
        XCTAssertNil(d("ssh -o"))
        XCTAssertNil(d("ssh 'server;rm'"))
    }
}

final class ReviewFixTests: XCTestCase {
    func testHiddenCharacters() {
        XCTAssertTrue(GitSignatureCheck.hidden("\u{202E}"))
        XCTAssertTrue(GitSignatureCheck.hidden("\u{200B}"))
        XCTAssertFalse(GitSignatureCheck.hidden("\n"))
        XCTAssertFalse(GitSignatureCheck.hidden("a"))
    }

    func testPairingNameCharset() {
        let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64URL
        let code = Data(repeating: 1, count: 16).base64URL
        XCTAssertNoThrow(try PairingLink("agentsign://pair?v=1&name=build-vm&url=https://a.b&key=\(key)&code=\(code)"))
        XCTAssertThrowsError(try PairingLink("agentsign://pair?v=1&name=Build%20VM&url=https://a.b&key=\(key)&code=\(code)"))
        XCTAssertThrowsError(try PairingLink("agentsign://pair?v=1&name=a,b&url=https://a.b&key=\(key)&code=\(code)"))
    }
}

final class KeyTagTests: XCTestCase {
    /// Keys made before the prefix came from the build keep their tags when the dotfile sets the
    /// old prefix, so an upgrade finds them.
    func testTagsKeepTheOldPrefix() {
        let prefix = "com.example.agentsign"
        XCTAssertEqual(PhoneKey.login.tagString(prefix: prefix), "com.example.agentsign.login")
        XCTAssertEqual(PhoneKey.git.tagString(prefix: prefix), "com.example.agentsign.git")
        XCTAssertEqual(PhoneKey.sshCA.tagString(prefix: prefix), "com.example.agentsign.ssh-ca")
        XCTAssertEqual(PhoneKey.transport.tagString(prefix: prefix), "com.example.agentsign.transport")
    }

    func testTagsFollowThePrefix() {
        XCTAssertEqual((PhoneKey.defaults + [.transport]).map { $0.tagString(prefix: "com.example.agentsign") },
                       ["com.example.agentsign.login", "com.example.agentsign.git", "com.example.agentsign.ssh-ca",
                        "com.example.agentsign.transport"])
        XCTAssertEqual(PhoneKey(name: "login-work")?.tagString(prefix: "p"), "p.login-work")
    }

    /// The three first keys keep their old comments, so public key lines already on hosts match.
    func testCommentsAndLabels() {
        XCTAssertEqual(PhoneKey.login.comment, "iphone-agent-sign-login")
        XCTAssertEqual(PhoneKey.git.comment, "iphone-agent-sign-git")
        XCTAssertEqual(PhoneKey.sshCA.comment, "iphone-agent-sign-ca")
        XCTAssertEqual(PhoneKey(name: "git-oss")?.comment, "iphone-agent-sign-git-oss")
        XCTAssertEqual(PhoneKey.login.label, "SSH login key")
        XCTAssertEqual(PhoneKey(name: "ssh-ca-lab")?.label, "SSH access key, lab")
        XCTAssertEqual(PhoneKey(name: "ssh-ca-lab")?.kind, .sshCA)
        XCTAssertNil(PhoneKey.transport.name)
        XCTAssertNil(PhoneKey.transport.kind)
    }

    func testNamesForPhoneKeys() {
        XCTAssertNotNil(PhoneKey(name: "login"))
        XCTAssertNotNil(PhoneKey(name: "git-work"))
        XCTAssertNil(PhoneKey(name: "transport"))
        XCTAssertNil(PhoneKey(name: "mac-login"))
        XCTAssertNil(PhoneKey(name: "yk-login"))
        XCTAssertNil(PhoneKey(name: "Login"))
        XCTAssertEqual(PhoneKey(name: "login"), .login)
    }
}

/// The rules for making, listing, and deleting the phone's keys.
final class KeyRulesTests: XCTestCase {
    func testSigningKeysFromTags() {
        let tags = ["p.transport", "p.ssh-ca", "p.login-work", "p.login", "q.git", "p.git", "p.mac-git", "p.bad name", "p."]
            .map { Data($0.utf8) } + [Data([0xff, 0xfe])]
        XCTAssertEqual(KeyRules.signingKeys(tags: tags, prefix: "p").map(\.raw), ["login", "git", "ssh-ca", "login-work"])
        XCTAssertEqual(KeyRules.signingKeys(tags: [], prefix: "p"), [])
    }

    func testSortsDefaultsFirst() {
        let keys = ["ssh-ca-z", "git-a", "git", "login-b", "login"].compactMap { PhoneKey(name: $0) }
        XCTAssertEqual(KeyRules.sorted(keys).map(\.raw), ["login", "git", "git-a", "login-b", "ssh-ca-z"])
    }

    func testNewName() {
        XCTAssertEqual(KeyRules.newName(kind: .login, label: "", existing: []), .ok("login"))
        XCTAssertEqual(KeyRules.newName(kind: .login, label: "", existing: ["login"]), .needsLabel("login"))
        XCTAssertEqual(KeyRules.newName(kind: .login, label: "work", existing: ["login-work"]), .exists("login-work"))
        XCTAssertEqual(KeyRules.newName(kind: .login, label: " ключ ", existing: []), .badCharacters)
        XCTAssertEqual(KeyRules.newName(kind: .git, label: "Work Laptop!", existing: ["login"]), .ok("git-work-laptop"))
        XCTAssertEqual(KeyRules.newName(kind: .sshCA, label: "lab", existing: []), .ok("ssh-ca-lab"))
        XCTAssertEqual(KeyRules.newName(kind: .login, label: String(repeating: "a", count: 40), existing: []), .tooLong)
        let full = (0..<KeyRules.maxKeys).map { "login-\($0)" }
        XCTAssertEqual(KeyRules.newName(kind: .git, label: "x", existing: full), .full)
    }

    func testDeleteRefusal() {
        let work = PhoneKey(name: "login-work")!
        XCTAssertNotNil(KeyRules.deleteRefusal(.transport, signing: ["login", "git"], relays: []))
        XCTAssertNil(KeyRules.deleteRefusal(.git, signing: ["login", "git"], relays: ["a", "b"]))
        XCTAssertNotNil(KeyRules.deleteRefusal(work, signing: ["login"], relays: []), "a key that does not exist")
        // The last signing key goes only when no relay is paired.
        XCTAssertEqual(KeyRules.deleteRefusal(.login, signing: ["login"], relays: ["build-vm"]),
                       "This is your last key, and build-vm needs at least one. Remove the relay first, or make another key.")
        XCTAssertNotNil(KeyRules.deleteRefusal(.login, signing: ["login"], relays: ["a", "b"]))
        XCTAssertNil(KeyRules.deleteRefusal(.login, signing: ["login"], relays: []))
    }

    func testFirstKeysAreNotOfferedAfterADelete() {
        XCTAssertTrue(KeyRules.needsFirstKeys(transportExists: false, signingCount: 3))
        XCTAssertTrue(KeyRules.needsFirstKeys(transportExists: true, signingCount: 0))
        XCTAssertFalse(KeyRules.needsFirstKeys(transportExists: true, signingCount: 1))
    }

    func testSyncSummary() {
        XCTAssertNil(KeyRules.syncSummary(failed: [], total: 0))
        XCTAssertEqual(KeyRules.syncSummary(failed: [], total: 1), "The relay has the new keys.")
        XCTAssertEqual(KeyRules.syncSummary(failed: [], total: 3), "All 3 relays have the new keys.")
        XCTAssertTrue(KeyRules.syncSummary(failed: ["b", "a"], total: 3)!.hasPrefix("Not sent to a, b."))
    }
}

/// A YubiKey key used for both logins and git signatures gets the right full check for each.
final class LoginOrSignatureTests: XCTestCase {
    func testPicksTheCheckFromTheData() throws {
        let t = CoreTests()
        let key = SSHSignature.p256PublicKeyBlob(x963: t.phoneGit.publicKey.x963Representation)
        let ctx = CheckContext(keyBlobs: ["yk-git": key], hostPins: [:], now: Date(timeIntervalSince1970: 1_000))
        // A git signature over a commit, with its payload: approvable as a git signature.
        var sig = t.request(key: "yk-git", data: t.sshsig(hash: Data(SHA512.hash(data: t.commit))), publicKey: key, payload: t.commit)
        var v = Checks.review(sig, relay: t.relay, context: ctx)
        XCTAssertEqual(v.status, .approvable)
        XCTAssertEqual(v.kindLabel, "GIT SIGNATURE")
        // The same key logging in (as GitHub does with 9c): approvable as a login.
        let s = Data(repeating: 9, count: 32)
        let login = t.request(key: "yk-git", data: t.userAuth(session: s, key: key), publicKey: key, binds: [t.bind(session: s)])
        v = Checks.review(login, relay: t.relay, context: ctx)
        XCTAssertEqual(v.status, .approvable)
        XCTAssertEqual(v.kindLabel, "SSH LOGIN")
        // Still strict: a tampered payload refuses, and junk data refuses.
        sig.payload = (t.commit + Data("x".utf8)).base64EncodedString()
        if case .refused = Checks.review(sig, relay: t.relay, context: ctx).status {} else { XCTFail("tampered payload passed") }
        let junk = t.request(key: "yk-git", data: Data("junk".utf8), publicKey: key)
        if case .refused = Checks.review(junk, relay: t.relay, context: ctx).status {} else { XCTFail("junk passed") }
    }
}
