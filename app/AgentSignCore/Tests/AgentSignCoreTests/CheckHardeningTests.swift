import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// Requests from a hostile VM or program: the card must say what is signed, or refuse.
final class CheckHardeningTests: XCTestCase {
    let core = CoreTests()
    // Not "hash": on a Mac, XCTestCase has a property with that name.
    let objectID = String(repeating: "a1", count: 20)
    let session = Data(repeating: 7, count: 32)

    // MARK: Builders

    func git(_ payload: Data, remote: String? = nil, change: (inout SignRequest) -> Void = { _ in }) -> Review {
        var r = core.request(key: "git", data: core.sshsig(hash: Data(SHA512.hash(data: payload))),
                             publicKey: core.gitBlob, payload: payload, remote: remote)
        change(&r)
        return Checks.review(r, relay: core.relay, context: core.context())
    }

    func git(_ payload: String, remote: String? = nil) -> Review { git(Data(payload.utf8), remote: remote) }

    func commit(_ message: String = "Subject\n", author: String = "Ada <a@x> 1700000000 +0000",
                committer: String? = nil, extra: String = "") -> String {
        "tree \(objectID)\nparent \(objectID)\nauthor \(author)\ncommitter \(committer ?? author)\n\(extra)\n\(message)"
    }

    func login(user: String = "root", pins: [String: String] = [:], hostbound: Bool = true,
               change: (inout SignRequest) -> Void = { _ in }) -> Review {
        var r = core.request(key: "login", data: core.userAuth(session: session, user: user, hostbound: hostbound ? core.hostBlob : nil),
                             publicKey: core.loginBlob, binds: [core.bind(session: session)])
        change(&r)
        return Checks.review(r, relay: core.relay, context: core.context(pins: pins))
    }

    func cert(_ keyName: String = "ssh-ca", change: (inout SignRequest) -> Void = { _ in }) -> Review {
        var r = core.request(key: keyName, data: core.hostBlob, publicKey: core.loginBlob)
        change(&r)
        return Checks.review(r, relay: core.relay, context: CheckContext(keyBlobs: [keyName: core.loginBlob], hostPins: [:],
                                                                        now: Date(timeIntervalSince1970: 1_000)))
    }

    func row(_ v: Review, _ label: String) -> Review.Row? { v.rows.first { $0.label == label } }

    func assertRefused(_ v: Review, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        if case .refused = v.status { return }
        XCTFail("not refused: \(what)", file: file, line: line)
    }

    // MARK: Git objects

    /// git reads an object that starts with "object" as a tag, whatever else is in it.
    func testATagNeverLooksLikeACommit() {
        let tag = "object \(objectID)\ntype commit\ntag v9.9.9\ntagger Ada <a@x> 1700000000 +0000\n"
        for extra in ["tree \(objectID)\n", "parent \(objectID)\n", "author Ada <a@x> 1 +0000\n", "committer Ada <a@x> 1 +0000\n",
                      "encoding UTF-8\n", "note x\n", "tag v1\n", "object \(objectID)\n"] {
            assertRefused(git(tag + extra + "\nFix typo\n"), extra)
        }
        for lines in ["type commit\nobject \(objectID)\ntag v1\n", "object \(objectID)\ntag v1\ntype commit\n", "object \(objectID)\ntype commit\n",
                      "object \(objectID)\ntype commit\ntag \n", "object \(objectID)\ntype branch\ntag v1\n", "object abc\ntype commit\ntag v1\n",
                      "tree \(objectID)\n" + tag] {
            assertRefused(git(lines + "\nFix typo\n"), lines)
        }
        let v = git(tag + "\nFix typo\n")
        XCTAssertEqual(v.status, .approvable)
        XCTAssertEqual(v.kindLabel, "GIT TAG SIGNATURE")
        XCTAssertEqual(row(v, "Tag")?.value, "v9.9.9")
        XCTAssertEqual(row(v, "Object")?.value, objectID)
        XCTAssertNil(row(v, "Tag type"))
        // Old tags have no tagger, and a tag can name something else than a commit.
        let blob = git("object \(objectID)\ntype blob\ntag v1\n\nx\n")
        XCTAssertEqual(blob.status, .approvable)
        XCTAssertEqual(row(blob, "Tag type")?.style, .warning)
    }

    func testCommitHeadersHaveOneOrder() {
        let a = "author Ada <a@x> 1 +0000\n", c = "committer Ada <a@x> 1 +0000\n", t = "tree \(objectID)\n", p = "parent \(objectID)\n"
        for bad in [t + a, t + c, t + a + a + c, t + a + c + c, t + a + c + a, t + t + a + c, t + a + p + c, t + a + c + p,
                    p + t + a + c, t + a + c + "object \(objectID)\n", t + a + c + "tag v1\n", t + a + c + "tagger Ada <a@x> 1 +0000\n",
                    t + " more\n" + a + c, t + a + " more\n" + c, "tree abc\n" + a + c, t + "parent abc\n" + a + c, a + c, ""] {
            assertRefused(git(bad + "\nSubject\n"), bad)
        }
        assertRefused(git(t + a + String(c.dropLast())), "no newline after the headers")
        for good in [t + a + c, t + p + a + c, t + p + p + a + c, t + a + c + "encoding UTF-8\n", t + a + c + "x y\n more\n more\n"] {
            XCTAssertEqual(git(good + "\nSubject\n").status, .approvable, good)
        }
        XCTAssertEqual(row(git(t + a + c + "x y\n more\n\nSubject\n"), "Header")?.value, "x (1)")
        let many = (0..<100).map { "h\($0) x\n" }.joined()
        assertRefused(git(t + a + c + many + "\nSubject\n"), "100 header names")
    }

    /// A combining mark makes one Character with the space or newline before it. git reads bytes.
    func testHeadersAreReadAsBytes() {
        assertRefused(git("object \(objectID)\ntype commit\ntag v1\ntree \u{301}x\n\nFix typo\n"), "space with a combining mark")
        let v = git(commit("One\n\u{301}Two\n"))
        XCTAssertEqual(v.title, "One")
        XCTAssertEqual(v.body.count, 1)
    }

    func testOtherCommitterWarns() {
        XCTAssertNil(row(git(commit(committer: "Ada <a@x> 1800000000 -0800")), "Committer"), "only the date differs")
        let v = git(commit(committer: "Mallory <m@x> 1700000000 +0000"))
        XCTAssertEqual(v.status, .approvable)
        XCTAssertEqual(row(v, "Committer"), .init("person.fill.questionmark", "Committer", "Mallory <m@x>", .warning))
    }

    func testOnlyARealDateIsLeftOut() {
        XCTAssertEqual(GitObject.who("Ada L <a@x> 1797465600 -0800"), "Ada L <a@x>")
        for s in ["Ada <a@x> nan other", "Ada <a@x> 0x10 Mallory", "Ada <a@x> 1700000000 Mallory", "Ada <a@x>", "", "a b c"] {
            XCTAssertEqual(GitObject.who(s), s)
        }
    }

    func testHiddenCharactersAreRefused() {
        for u in ["\u{2028}", "\u{2029}", "\u{3164}", "\u{115F}", "\u{1160}", "\u{FFA0}", "\u{034F}", "\u{FE00}", "\u{E0101}",
                  "\u{2800}", "\u{202E}", "\u{200B}", "\u{7}", "\u{85}", "\u{AD}"] {
            let name = u.unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ")
            assertRefused(git(commit("Fix typo\(u) more\n")), "\(name) in the subject")
            assertRefused(git(commit(author: "Ada\(u) <a@x> 1 +0000")), "\(name) in the author")
            XCTAssertNil(GitRemote.display("https://github.com/a\(u)/b"), name)
        }
        for ok in ["Warn \u{26A0}\u{FE0F} here", "Step 1\u{FE0F}\u{20E3}", "Café 日本 \u{1F680}"] {
            XCTAssertEqual(git(commit(ok + "\n")).status, .approvable, ok)
            XCTAssertEqual(git(commit(ok + "\n")).title, ok)
        }
        // Text must not line up in columns, so a tab or a run of spaces shows as one space.
        XCTAssertEqual(git(commit("Tab\t \u{3000}here\n")).title, "Tab here")
    }

    /// Common in generated messages, so not refused, but never without a sign.
    func testStrayVariationSelectorsAreMarked() {
        for (text, shown) in [("ok \u{2713}\u{FE0F}", "ok \u{2713}\u{FFFD}"), ("a\u{FE0E}b", "a\u{FFFD}b"), ("1\u{FE0F}", "1\u{FFFD}"),
                              ("\u{FE0F}", "\u{FFFD}"), ("\u{26A0}\u{FE0F}\u{FE0F}", "\u{26A0}\u{FE0F}\u{FFFD}")] {
            let v = git(commit("\(text)\n\n\(text)\n", author: "Ada\(text) <a@x> 1 +0000"))
            XCTAssertEqual(v.status, .approvable, shown)
            XCTAssertEqual(v.title, shown)
            XCTAssertEqual(v.body, [shown])
            XCTAssertEqual(row(v, "Author")?.value, "Ada\(shown) <a@x>")
            XCTAssertEqual(row(v, "Hidden characters")?.style, .warning, shown)
            // In the subject, the body, the author, and the committer.
            XCTAssertTrue(row(v, "Hidden characters")?.value.hasSuffix(": 4") == true, shown)
            XCTAssertNil(GitRemote.display("https://github.com/a\(text)/b"), shown)
        }
        // Also where the card does not show the text itself.
        let far = git(commit("Subject\n\n" + String(repeating: "line\n", count: 20) + "x\u{FE0F}\n"))
        XCTAssertNotNil(row(far, "Hidden characters"))
        XCTAssertNil(row(git(commit("Warn \u{26A0}\u{FE0F} here\n")), "Hidden characters"))
    }

    /// git skips lines of ASCII spaces only: `git log --format=%s` starts at a line of U+00A0.
    func testALineOfOtherSpacesIsTheSubject() {
        for space in ["\u{A0}", "\u{3000}", " \u{2003} "] {
            let v = git(commit(" \t\n\(space)\nreal\n"))
            XCTAssertEqual(v.status, .approvable)
            XCTAssertEqual(v.title, "(blank first line)")
            XCTAssertEqual(v.body, ["real"])
            XCTAssertEqual(row(v, "Subject")?.style, .warning)
        }
        XCTAssertEqual(git(commit("Real\n\n\u{A0}\n")).body, [" "])
    }

    func testCutTextSaysSo() {
        let long = String(repeating: "word ", count: 300) + "and disable the check"
        let v = git(commit(long + "\n\n" + long + "\n"))
        XCTAssertEqual(v.status, .approvable)
        XCTAssertTrue(v.title.hasSuffix("… (+1021 characters)"), v.title)
        XCTAssertTrue(v.body[0].hasSuffix("… (+1021 characters)"), v.body[0])
        XCTAssertEqual(row(v, "Subject")?.style, .warning)
        XCTAssertNil(row(git(commit()), "Subject"))
        let who = git(commit(author: String(repeating: "A", count: 300) + " <a@x> 1 +0000"))
        XCTAssertTrue(row(who, "Author")!.value.hasSuffix("… (+106 characters)"), row(who, "Author")!.value)
        // A first line of ASCII spaces is not a subject: git skips it too.
        XCTAssertEqual(git(commit("  \n\t\nReal\n \n \nBody\n \n")).title, "Real")
        XCTAssertEqual(git(commit("  \n\t\nReal\n \n \nBody\n \n")).body, ["Body"])
        XCTAssertEqual(git(commit(" \n")).title, "(no message)")
    }

    // MARK: Text from the VM

    func testVMTextIsCleaned() {
        let v = git(Data(commit().utf8)) { r in
            r.caller?.cwd = "/w/\u{202E}terces\nHost: ok\tx"
            r.caller?.chain = ["git\nRepo: x", String(repeating: "b", count: 100)]
            r.caller?.user = "ops\u{3164}"
        }
        XCTAssertEqual(row(v, "Repo")?.value, "/w/\u{FFFD}terces Host: ok x")
        XCTAssertEqual(row(v, "Caller")?.value, "git\u{FFFD}Repo: x < " + String(repeating: "b", count: 64) + "…, as ops\u{FFFD}")
        let deep = git(Data(commit().utf8)) { $0.caller?.cwd = "/" + String(repeating: "d", count: 5000) + "/repo" }
        let cwd = row(deep, "Repo")!.value
        XCTAssertTrue(cwd.hasPrefix("…") && cwd.hasSuffix("/repo") && cwd.count == 201, cwd)
        XCTAssertEqual(git(Data(commit().utf8)) { $0.state = "failed"; $0.result = "a\u{202E}\nb" }.status, .finished("Failed: a\u{FFFD}\u{FFFD}b"))
        let sig = core.request(key: "git", data: core.sshsig(namespace: "a\u{202E}\n", hash: Data()), publicKey: core.gitBlob)
        XCTAssertEqual(Checks.review(sig, relay: core.relay, context: core.context()).status, .refused("Namespace is a\u{FFFD}\u{FFFD}, not git"))
    }

    func testARemoteThatIsNotShownLeavesASign() {
        XCTAssertEqual(row(git(commit(), remote: "https://github.com/\u{202E}evil"), "Remote")?.style, .warning)
        for none in [nil, "", "  ", "https://github.com/a/b"] as [String?] {
            XCTAssertNil(row(git(commit(), remote: none), "Remote"))
        }
    }

    // MARK: Logins

    func testLoginUserNames() throws {
        let pins = [try SSHPublicKey(blob: core.hostBlob).fingerprint: "prod"]
        let plain = login(pins: pins)
        XCTAssertEqual(plain.title, "root@prod")
        XCTAssertEqual(row(plain, "User")?.value, "root")
        XCTAssertFalse(plain.rows.contains { [.warning, .danger].contains($0.style) }, "\(plain.rows)")
        // OpenSSH logs in as root for this, and ignores the rest.
        let styled = login(user: "root:deploy@staging", pins: pins)
        XCTAssertEqual(styled.status, .approvable)
        XCTAssertEqual(styled.title, "root:…@prod")
        XCTAssertEqual(row(styled, "User")?.value, "root")
        XCTAssertEqual(row(styled, "After the user")?.style, .warning)
        XCTAssertTrue(row(styled, "After the user")!.value.hasPrefix(":deploy@staging "))
        XCTAssertNotNil(row(login(user: "root:\u{301}x"), "After the user"), "a combining mark after the colon")
        for ok in ["DOMAIN\\ada", "a.b-c_d", "ada@example.com", "user%host#22=x", String(repeating: "a", count: 128)] {
            XCTAssertEqual(login(user: ok, pins: pins).title, ok + "@prod")
        }
        for bad in ["", " ", ":x", "root\n", "root\tx", "root:\u{202E}x", "root\u{3164}", String(repeating: "a", count: 129)] {
            assertRefused(login(user: bad), bad.debugDescription)
        }
    }

    func testLoginWithoutTheHostKeyWarns() {
        let warning = row(login(hostbound: false), "Host check")
        XCTAssertEqual(warning?.style, .warning)
        // Not only old servers: these git hosts do not offer the host-bound method.
        XCTAssertTrue(warning?.value.contains("GitLab.com and Bitbucket") == true)
        XCTAssertNil(row(login(), "Host check"))
    }

    func testANameInUseGetsNoOneTapTrust() {
        XCTAssertEqual(login(pins: ["SHA256:other": "elsewhere"]).suggestedHostName, "server")
        let v = login(pins: ["SHA256:other": "Server"])
        XCTAssertNotNil(v.unknownHostKey)
        XCTAssertNil(v.suggestedHostName)
        XCTAssertEqual(row(v, "Host name")?.style, .danger)
        // A letter from another alphabet, or one with a mark that does not show, is no suggestion.
        for name in ["s\u{435}rver", "server\u{3164}", "server\u{200D}"] {
            XCTAssertNil(SSHLoginCheck.destination("ssh \(name)"), name)
        }
    }

    #if !os(iOS) // iOS starts no processes
    /// Host certificates made by ssh-keygen, one for each key type that ssh-keygen makes.
    func testLoginToAServerWithAHostCertificate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-sign-hostcert-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func keygen(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitForEnd()
            XCTAssertEqual(p.terminationStatus, 0, "\(args)")
        }
        func blob(_ name: String) throws -> Data {
            let line = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8).split(separator: " ")
            return try XCTUnwrap(Data(base64Encoded: String(line[1])))
        }
        let ca = dir.appendingPathComponent("ca").path
        try keygen(["-q", "-t", "ed25519", "-N", "", "-f", ca])
        for (type, bits) in [("ed25519", "256"), ("ecdsa", "256"), ("ecdsa", "384"), ("ecdsa", "521"), ("rsa", "2048")] {
            let key = dir.appendingPathComponent(type + bits).path
            try keygen(["-q", "-t", type, "-b", bits, "-N", "", "-f", key])
            try keygen(["-q", "-s", ca, "-I", "host", "-h", "-n", "server", key + ".pub"])
            let (host, isCertificate) = try SSHPublicKey.hostKey(blob: try blob(type + bits + "-cert.pub"))
            XCTAssertTrue(isCertificate)
            XCTAssertEqual(host, try SSHPublicKey(blob: try blob(type + bits + ".pub")))
        }
        XCTAssertFalse(try SSHPublicKey.hostKey(blob: core.hostBlob).isCertificate)

        // The test host key, with a certificate around it.
        try (try SSHPublicKey(blob: core.hostBlob).line(comment: "h") + "\n")
            .write(to: dir.appendingPathComponent("h.pub"), atomically: true, encoding: .utf8)
        try keygen(["-q", "-s", ca, "-I", "host", "-h", "-n", "server", dir.appendingPathComponent("h.pub").path])
        let cert = try blob("h-cert.pub")
        func review(bound: Data, signer: Curve25519.Signing.PrivateKey? = nil, pins: [String: String] = [:]) -> Review {
            var bind = core.bind(session: session, signer: signer)
            bind.hostKey = cert.base64EncodedString()
            let r = core.request(key: "login", data: core.userAuth(session: session, hostbound: bound), publicKey: core.loginBlob, binds: [bind])
            return Checks.review(r, relay: core.relay, context: core.context(pins: pins))
        }
        let fp = try SSHPublicKey(blob: core.hostBlob).fingerprint
        let unknown = review(bound: cert)
        XCTAssertEqual(unknown.status, .approvable)
        XCTAssertEqual(unknown.unknownHostKey, fp)
        XCTAssertNotNil(row(unknown, "Host certificate"))
        XCTAssertFalse(unknown.visibleRows(showDetails: false).contains { $0.label == "Host certificate" })
        XCTAssertEqual(review(bound: cert, pins: [fp: "prod"]).title, "root@prod")
        // The signed login must name the same certificate, and the plain key must have signed.
        XCTAssertEqual(review(bound: core.hostBlob).status, .refused("Login names another host key"))
        XCTAssertEqual(review(bound: cert, signer: Curve25519.Signing.PrivateKey()).status, .refused("Host signature does not verify"))
        for n in [cert.count - 1, cert.count / 2, 40] { XCTAssertThrowsError(try SSHPublicKey.hostKey(blob: cert.prefix(n))) }
        XCTAssertThrowsError(try SSHPublicKey.hostKey(blob: cert + Data([0])))
        // A user certificate is no host key, and a host certificate is no key to certify.
        try keygen(["-q", "-s", ca, "-I", "user", "-n", "root", dir.appendingPathComponent("h.pub").path])
        XCTAssertThrowsError(try SSHPublicKey.hostKey(blob: try blob("h-cert.pub")))
        XCTAssertThrowsError(try SSHPublicKey(blob: cert))
    }
    #endif

    // MARK: Certificates and request IDs

    func testRequestIDForm() throws {
        let good = core.request(key: "git", data: Data(), publicKey: core.gitBlob)
        XCTAssertTrue(good.hasValidID)
        for bad in ["", "abc", "AAA BBB", "AAAAAAAAAAAAAAAAAAAAA\n", "AAAAAAAAAAAAAAAAAAAAAB", "AAAAAAAAAAAAAAAAAAAAA=",
                    "AAAAAAAAAAAAAAAAAAAA==", "+AAAAAAAAAAAAAAAAAAAAA", "AAAAAAAAAAAAAAAAAAAAAAA", "AAAAAAAAAAAAAAAAAAAAAA\u{301}"] {
            assertRefused(cert { $0.id = bad }, bad.debugDescription)
            var r = good
            r.id = bad
            XCTAssertThrowsError(try SSHCertCheck().certificate(request: r, data: core.hostBlob, relayName: "build-vm", duration: 900,
                                                                caKey: core.loginBlob) { _ in Data() }, bad.debugDescription)
        }
        XCTAssertNoThrow(try SSHCertCheck().certificate(request: good, data: core.hostBlob, relayName: "build-vm", duration: 900,
                                                        caKey: core.loginBlob) { _ in Data() })
    }

    /// Every device signs the same times, and the key ID ends with the end time.
    func testCertificateTimes() throws {
        for key in ["ssh-ca", "yk-ca", "mac-ssh-ca"] {
            let r = core.request(key: key, data: core.hostBlob, publicKey: core.loginBlob)
            func certificate(_ seconds: Int?) throws -> Data {
                try SSHCertCheck(keyName: key).certificate(request: r, data: core.hostBlob, relayName: "build-vm", duration: seconds,
                                                           caKey: core.loginBlob) { _ in Data() }
            }
            for seconds in [900, 3600, 14400, 28800] {
                let before = Int(Date().timeIntervalSince1970), cert = try certificate(seconds), after = Int(Date().timeIntervalSince1970)
                let ids = (before...after).map { t in
                    var w = SSHWriter()
                    w.string("agent-sign build-vm req=\(r.id) until=\(t + seconds)")
                    return w.data
                }
                XCTAssertTrue(ids.contains { cert.range(of: $0) != nil }, "\(key) \(seconds)")
            }
            for seconds in [nil, 0, 120, 901, 28801] { XCTAssertThrowsError(try certificate(seconds), "\(key) \(seconds ?? -1)") }
        }
    }

    func testCertificateCard() throws {
        let phone = cert(), desk = cert("yk-ca")
        XCTAssertEqual(phone.status, .approvable)
        for v in [phone, desk] {
            XCTAssertEqual(row(v, "Allows")?.value, "New SSH logins until the time ends")
            XCTAssertEqual(row(v, "Certified key")?.value, try SSHPublicKey(blob: core.hostBlob).fingerprint)
            XCTAssertEqual(row(v, "Principal")?.value, "agent-sign-build-vm")
            XCTAssertEqual(v.visibleRows(showDetails: false).map(\.label), ["Allows", "Caller"])
            XCTAssertTrue(v.hasDetails)
        }
    }

    func testARenamedRelayIsToldBeforeTheApproval() {
        XCTAssertEqual(cert { $0.relay = "new-name\n" }.status, .refused("The relay was renamed to new-name\u{FFFD}. Pair it again"))
        // Only a certificate holds the relay's name.
        XCTAssertEqual(login { $0.relay = "new-name" }.status, .approvable)
        XCTAssertEqual(git(Data(commit().utf8)) { $0.relay = "new-name" }.status, .approvable)
    }

    // MARK: Names

    func testNamesAreCheckedAsBytes() {
        let key = core.relayKey.publicKey.rawRepresentation.base64URL, code = Data(repeating: 1, count: 16).base64URL
        for bad in ["mac-1\u{FE0F}\u{20E3}", "build-vm\u{200D}", "a\u{332}", "a\u{301}b", "", "A", "a b", String(repeating: "a", count: 33)] {
            XCTAssertFalse(KeyNames.isValidRelayName(bad), bad.debugDescription)
            var c = URLComponents(string: "agentsign://pair?v=1&url=https://a.b&key=\(key)&code=\(code)")!
            c.queryItems!.append(.init(name: "name", value: bad))
            XCTAssertThrowsError(try PairingLink(c.string!), bad.debugDescription)
        }
        XCTAssertTrue(KeyNames.isValidRelayName(String(repeating: "a", count: 32)))
        XCTAssertEqual(KeyNames.slug("Mac 1\u{FE0F}\u{20E3}"), "mac-1")
        XCTAssertEqual(KeyNames.make(kind: .git, label: "Mac 1\u{FE0F}\u{20E3}", prefix: ""), "git-mac-1")
        XCTAssertEqual(KeyNames.slug("cafe\u{301} 2\u{332}x"), "cafe-2-x")
    }

    // MARK: Time

    /// Each input is as large as a relay takes (1 MiB). Quadratic work on one takes minutes.
    func testLargeInputsStayFast() throws {
        let n = 1 << 20
        let nl = Data(repeating: 0x0A, count: n)
        let head = Data(commit("Subject\n").utf8)
        func timed(_ what: String, _ body: () throws -> Void) rethrows {
            let start = Date()
            try body()
            XCTAssertLessThan(Date().timeIntervalSince(start), 20, what)
        }
        timed("newlines") {
            let v = git(head + nl + Data("x".utf8))
            XCTAssertEqual(v.body, ["x"])
        }
        timed("newlines at the end") { XCTAssertEqual(git(head + nl).body, []) }
        timed("blank lines") { _ = git(head + Data(String(repeating: " \n", count: n / 2).utf8) + Data("x".utf8)) }
        timed("one line") { XCTAssertEqual(git(commit(String(repeating: "a", count: n))).status, .approvable) }
        timed("combining marks") { _ = git(commit("a" + String(repeating: "\u{301}", count: n / 2))) }
        timed("header names") { assertRefused(git(commit(extra: (0..<n / 9).map { "h\($0) x\n" }.joined())), "many names") }
        timed("one header, many times") { XCTAssertEqual(git(commit(extra: String(repeating: "h x\n", count: n / 4))).status, .approvable) }
        timed("parents") { _ = git("tree \(objectID)\n" + String(repeating: "parent \(objectID)\n", count: n / 48) + "\n") }
        timed("mpint") {
            var w = SSHWriter()
            w.string(Data(count: n))
            var r = SSHReader(w.data)
            XCTAssertEqual(try? r.mpint(), Data())
            w.mpint(Data(count: n))
        }
        try timed("RSA key") {
            var w = SSHWriter()
            w.string("ssh-rsa")
            w.mpint(Data(repeating: 1, count: n / 2))
            w.mpint(Data(repeating: 1, count: n / 2))
            XCTAssertThrowsError(try SSHPublicKey(blob: w.data))
        }
        timed("user name") { assertRefused(login(user: String(repeating: "\u{301}", count: n / 2)), "long user") }
        let long = String(repeating: "/\u{301}", count: n / 3)
        timed("caller") {
            let v = git(Data(commit().utf8), remote: long) { r in
                r.caller = .init(user: long, cmdline: "ssh " + long, cwd: long, chain: [String](repeating: long, count: 3))
            }
            for r in v.rows { XCTAssertLessThan(r.value.unicodeScalars.count, 600, r.label) }
        }
        timed("command line") { _ = login { $0.caller?.cmdline = "ssh " + String(repeating: "-o x ", count: n / 5) } }
    }

    // MARK: Random input

    /// SplitMix64, so a failure repeats with its seed.
    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    static let snippets: [Data] = ["\n", " ", "\n\n", "tree ", "object ", "tag v1\n", "type commit\n", "parent ", "author ", "committer ",
                                   "\u{202E}", "\u{301}", "\u{FE0F}", "\u{2028}", "\u{3164}", ":", "@", "\0", "SSHSIG"].map { Data($0.utf8) }
        + [Data([0xFF]), Data([0, 0, 0, 0]), Data([0xFF, 0xFF, 0xFF, 0xFF]), Data([0x7F, 0xFF, 0xFF, 0xFF]), Data([0, 0, 0, 1])]

    /// Changes bytes, cuts, repeats, and inserts pieces that mean something to a check.
    func mutate(_ d: Data, _ g: inout Seeded) -> Data {
        var b = [UInt8](d)
        for _ in 0..<Int.random(in: 1...4, using: &g) {
            let i = Int.random(in: 0...b.count, using: &g), j = Int.random(in: i...min(b.count, i + 60), using: &g)
            switch Int.random(in: 0..<5, using: &g) {
            case 0 where i < b.count: b[i] = UInt8.random(in: 0...255, using: &g)
            case 1: b.removeSubrange(i..<j)
            case 2: b.insert(contentsOf: b[i..<j], at: Int.random(in: 0...b.count, using: &g))
            case 3: b.insert(contentsOf: Self.snippets.randomElement(using: &g)!, at: i)
            default: b = Array(b[..<i]) + b[j...]
            }
        }
        return Data(b)
    }

    /// Whatever the input: no trap, and a card that can be approved shows no hidden character and
    /// calls the object what git would call it.
    func assertSafe(_ v: Review, payload: Data? = nil, seed: UInt64) {
        for text in [v.title, CardText.banner(v).title, CardText.banner(v).body] + v.body + v.rows.map(\.value) {
            XCTAssertFalse(ShownText.hasHidden(text), "seed \(seed): \(text.debugDescription)")
            XCTAssertLessThan(text.unicodeScalars.count, 700, "seed \(seed)")
        }
        for r in v.rows {
            XCTAssertFalse(r.value.unicodeScalars.contains("\n"), "seed \(seed): \(r)")
            _ = r.displayValue
        }
        for details in [true, false] { _ = (v.visibleRows(showDetails: details), v.visibleBody(showDetails: details)) }
        for w in [DeviceWords.iPhone, .mac] {
            var state = CardState(phase: .ready, timeLeft: 9, now: Date(timeIntervalSince1970: 0))
            state.choices.showDetails = true
            let card = CardModel(v, relay: "build-vm", state: state, words: w)
            XCTAssertEqual(card.approve != nil, v.status == .approvable, "seed \(seed)")
            for text in CardModelTests.strings(card, skip: []) {
                XCTAssertFalse(ShownText.hasHidden(text) || text.contains("\n") || text.contains("\t"), "seed \(seed): \(text.debugDescription)")
            }
        }
        if v.status == .approvable, let payload {
            XCTAssertEqual(v.verb, payload.starts(with: Data("object ".utf8)) ? "Sign tag" : "Sign commit", "seed \(seed)")
            XCTAssertEqual(row(v, "Tag") != nil, v.verb == "Sign tag", "seed \(seed)")
        }
    }

    func testRandomGitPayloads() {
        let bases = [commit("Subject\n\nBody\n"), commit(extra: "mergetag object \(objectID)\n type commit\n"),
                     "object \(objectID)\ntype commit\ntag v1\ntagger Ada <a@x> 1 +0000\n\nRelease\n"].map { Data($0.utf8) }
        var approvable = 0
        for seed in 0..<UInt64(4000) {
            var g = Seeded(state: seed)
            let p = mutate(bases.randomElement(using: &g)!, &g)
            let v = git(p)
            if v.status == .approvable { approvable += 1 }
            assertSafe(v, payload: p, seed: seed)
        }
        // The changes must not break every payload, or the loop shows nothing.
        XCTAssertGreaterThan(approvable, 200)
    }

    func testRandomWireData() throws {
        let login = core.userAuth(session: session, hostbound: core.hostBlob)
        let sig = core.sshsig(hash: Data(SHA512.hash(data: core.commit)))
        let bind = core.bind(session: session)
        let keys = [core.loginBlob, core.hostBlob]
        for seed in 0..<UInt64(4000) {
            var g = Seeded(state: seed)
            var r = core.request(key: "login", data: mutate(login, &g), publicKey: core.loginBlob, binds: [bind])
            assertSafe(Checks.review(r, relay: core.relay, context: core.context()), seed: seed)
            r.data = login.base64EncodedString()
            r.binds = [.init(hostKey: mutate(core.hostBlob, &g).base64EncodedString(), sessionID: bind.sessionID,
                             signature: mutate(Data(base64Encoded: bind.signature)!, &g).base64EncodedString(), forwarding: false)]
            let v = Checks.review(r, relay: core.relay, context: core.context())
            assertSafe(v, seed: seed)
            let changed = core.request(key: "git", data: mutate(sig, &g), publicKey: core.gitBlob, payload: core.commit)
            assertSafe(Checks.review(changed, relay: core.relay, context: core.context()), seed: seed)
            let blob = mutate(keys.randomElement(using: &g)!, &g)
            assertSafe(cert { $0.data = blob.base64EncodedString() }, seed: seed)
            if let k = try? SSHPublicKey(blob: blob) { _ = k.verify(signatureBlob: mutate(blob, &g), over: login) }
            var reader = SSHReader(blob)
            while (try? reader.string()) != nil {}
            XCTAssertLessThanOrEqual(reader.offset, blob.count)
        }
    }

    func testRandomCallerText() {
        for seed in 0..<UInt64(3000) {
            var g = Seeded(state: seed)
            func text(_ s: String) -> String { String(decoding: mutate(Data(s.utf8), &g), as: UTF8.self) }
            let remote = text("ssh://git@github.com:22/acme/w.git?x#y")
            let cmdline = text("ssh -o X=1 -p 22 root@server.example:22 true")
            let v = git(core.commit, remote: remote) { r in
                r.caller = .init(user: text("ops"), cmdline: cmdline, cwd: text("/home/ops/w"), chain: [text("git"), text("bash")])
                r.result = text("approved on mac")
            }
            assertSafe(v, seed: seed)
            assertSafe(self.login { $0.caller?.cmdline = cmdline }, seed: seed)
            let name = text("git-work-1")
            XCTAssertEqual(KeyNames.isValidRelayName(name), name.range(of: "\\A[a-z0-9-]{1,32}\\z", options: .regularExpression) != nil, "seed \(seed)")
            let slug = KeyNames.slug(name)
            XCTAssertTrue(slug.isEmpty || slug.utf8.allSatisfy { $0 < 0x80 }, "seed \(seed)")
        }
    }

    // MARK: What git really signs

    #if !os(iOS) // iOS starts no processes
    /// The payloads of real commits and tags pass the strict order of headers.
    func testRealGitPayloads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-sign-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // In place of ssh-keygen: keeps each payload, and gives git a signature to store.
        let script = """
        set -e
        cat > keep <<'EOF'
        #!/bin/sh
        for f; do :; done
        n=$(ls "$OUT" | wc -l | tr -d ' ')
        cp "$f" "$OUT/$(printf %02d "$n")"
        printf -- '-----BEGIN SSH SIGNATURE-----\\nAAAA\\n-----END SSH SIGNATURE-----\\n' > "$f.sig"
        EOF
        chmod +x keep
        mkdir out repo home; export OUT="$PWD/out" HOME="$PWD/home" GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
        keep="$PWD/keep"; cd repo; git init -q
        git config user.name 'Ada L'; git config user.email a@x
        git config gpg.format ssh; git config gpg.ssh.program "$keep"; git config user.signingkey /dev/null
        git commit -q -S --allow-empty -m First
        git commit -q -S --allow-empty --allow-empty-message -m ''
        git commit -q -S --allow-empty --amend -m 'Second, amended'
        base=$(git symbolic-ref --short HEAD)
        git checkout -q -b side HEAD~1; git commit -q -S --allow-empty -m Side
        git tag -s -m 'Side release' v1
        git tag -s -m '' v2
        git checkout -q "$base"; git merge -q -S --no-ff -m 'Merge the tag' v1
        git -c i18n.commitEncoding=UTF-8 commit -q -S --allow-empty --author 'Bob <b@x>' -m "$(printf 'By Bob\\n\\nBody')"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        p.currentDirectoryURL = dir
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let log = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitForEnd()
        XCTAssertEqual(p.terminationStatus, 0, log)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("out").path).sorted()
        let reviews = try files.map { git(try Data(contentsOf: dir.appendingPathComponent("out/" + $0))) }
        XCTAssertEqual(reviews.map(\.status), Array(repeating: .approvable, count: 8), log)
        XCTAssertEqual(reviews.map(\.title), ["First", "(no message)", "Second, amended", "Side", "Side release", "(no message)", "Merge the tag", "By Bob"])
        XCTAssertEqual(reviews.map(\.verb).filter { $0 == "Sign tag" }.count, 2)
        guard reviews.count == 8 else { return }
        XCTAssertEqual(row(reviews[4], "Tag")?.value, "v1")
        XCTAssertEqual(row(reviews[6], "Merge")?.value, "2 parents")
        XCTAssertEqual(row(reviews[6], "Header")?.value, "mergetag (1)")
        XCTAssertEqual(row(reviews[7], "Author")?.value, "Bob <b@x>")
        XCTAssertEqual(row(reviews[7], "Committer")?.value, "Ada L <a@x>")
    }
    #endif
}
