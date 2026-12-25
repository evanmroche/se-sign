import Foundation
import XCTest
@testable import AgentSignCore

/// The steps that put a public key where it is used.
final class KeyInstallTests: XCTestCase {
    private let line = "ecdsa-sha2-nistp256 AAAAKEY iphone-agent-sign-login"

    private func install(_ name: String, relay: String? = "build-vm", isDone: Bool = false) throws -> KeyInstall {
        KeyInstall(try XCTUnwrap(PhoneKey(name: name)), line: line, relay: relay, isDone: isDone)
    }

    /// Each one says what fails until then, and shows the whole key in a command.
    func testEachKindHasStepsWithTheKey() throws {
        for name in ["login", "git", "ssh-ca", "login-work"] {
            let k = try install(name)
            XCTAssertGreaterThanOrEqual(k.steps.count, 3)
            XCTAssertTrue(k.steps.flatMap(\.commands).contains { $0.line.contains(line) }, name)
            XCTAssertTrue(k.share.contains(line), name)
            XCTAssertFalse(k.why.isEmpty)
        }
    }

    #if os(macOS)
    /// The real shell: twice, on a file whose last line has no end.
    func testTheLoginCommandAddsOneWholeLine() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".ssh/authorized_keys")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("ssh-ed25519 OLD old".utf8).write(to: file)
        let command = try XCTUnwrap(try install("login").steps[1].commands.first?.line)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        p.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"]
        try p.run()
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines, ["ssh-ed25519 OLD old", line])
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }
    #endif

    func testTheAccessLineNamesTheRelay() throws {
        let k = try install("ssh-ca", relay: "lab-vm")
        XCTAssertTrue(k.share.contains("\ncert-authority,principals=\"agent-sign-lab-vm\","))
        XCTAssertEqual(k.steps, ServerSetup(relay: "lab-vm", accessKey: line).page(.access).steps, "one guide, not two")
        XCTAssertFalse(k.share.contains("CA_KEY"))
        // The helper uses `ssh-ca` when nothing names another key.
        let second = try install("ssh-ca-2027", relay: "lab-vm")
        XCTAssertTrue(second.share.contains("\necho CA_KEY=ssh-ca-2027 >> /etc/agent-sign/unlock.conf\n"))
        XCTAssertEqual(second.steps.count, k.steps.count)
    }

    func testTheMainButtonIsTheFirstOpenKey() throws {
        let access = try install("ssh-ca")
        XCTAssertEqual([try install("login"), try install("git"), access].next?.id, "login")
        XCTAssertEqual([try install("login", isDone: true), try install("git"), access].next?.id, "git")
        XCTAssertNil([try install("login", isDone: true), try install("git", isDone: true), access].next, "the access key is a choice")
    }

    /// Logins work when only the key for commits is left.
    func testTheLineOverTheKeysThatAreLeft() throws {
        let access = try install("ssh-ca")
        XCTAssertEqual([try install("login"), try install("git"), access].left, "Now install your new keys. Until then, logins fail.")
        XCTAssertEqual([try install("login", isDone: true), try install("git"), access].left,
                       "Now install your new key. Until then, GitHub shows your commits as Unverified.")
        XCTAssertNil([try install("login", isDone: true), try install("git", isDone: true), access].left)
        XCTAssertEqual([try install("login", isDone: true), try install("login-work"), access].left,
                       "Now install your new key. Until then, it does not work.")
        XCTAssertEqual([try install("login", isDone: true), try install("login-work"), try install("git-work")].left,
                       "Now install your new keys. Until then, they do not work.")
    }
}
