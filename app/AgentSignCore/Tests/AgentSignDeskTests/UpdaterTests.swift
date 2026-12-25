#if os(macOS)
import Foundation
import XCTest
@testable import AgentSignCore
import CryptoKit
@testable import agent_sign_desk

/// The header lines of a well formed commit.
let commitHeaders = "tree \(String(repeating: "1", count: 40))\nauthor A <a@x> 1 +0000\ncommitter A <a@x> 1 +0000\n"

/// The parts of the updater that need no files.
final class UpdateLogicTests: XCTestCase {
    func commitObject(_ message: String, headers: String = commitHeaders) -> Data {
        Data((headers + "\n" + message).utf8)
    }

    func testReleaseMarker() {
        for m in ["Agent Sign release: 1.2", "Agent Sign release: fix\n\nBody\n", "Agent Sign release:  x\n"] {
            XCTAssertTrue(UpdateLogic.isRelease(commitObject(m)), m)
        }
        for m in ["", "Fix a typo", "Agent Sign release: ", "Agent Sign release:  \t\n", "Agent Sign release:\nfoo", "Agent Sign release:x",
                  "agent sign release: x", " Agent Sign release: x", "Fix\n\nAgent Sign release: x", "Revert \"Agent Sign release: x\""] {
            XCTAssertFalse(UpdateLogic.isRelease(commitObject(m)), m)
        }
        // The marker counts in the message only, and in a commit only.
        XCTAssertFalse(UpdateLogic.isRelease(commitObject("Fix", headers: commitHeaders + "x Agent Sign release: x\n")))
        XCTAssertFalse(UpdateLogic.isRelease(commitObject("Agent Sign release: x", headers: "object 1\ntype commit\ntag v\n")))
    }

    func testReleaseName() {
        for (m, want) in [("Agent Sign release: 1.4.0", "1.4.0"), ("Agent Sign release: 1.4.0-rc1 more\n\nBody", "1.4.0-rc1"), ("Agent Sign release: fix", ""),
                          ("Agent Sign release: 1/2", ""), ("Agent Sign release: 1\(String(repeating: "0", count: 32))", "")] {
            XCTAssertEqual(UpdateLogic.releaseName(commitObject(m)), want, m)
        }
        XCTAssertNil(UpdateLogic.releaseName(commitObject("Fix")))
    }

    func testParseSource() {
        let c = String(repeating: "a", count: 40)
        func parse(repo: String = "/r", branch: String = "main", commit: String) -> UpdateLogic.Source? {
            UpdateLogic.parseSource(Data(#"{"repo":"\#(repo)","branch":"\#(branch)","commit":"\#(commit)"}"#.utf8))
        }
        XCTAssertEqual(parse(commit: c)?.commit, c)
        XCTAssertNil(parse(commit: "abc"))
        XCTAssertNil(parse(commit: c.uppercased()))
        XCTAssertNil(parse(repo: "r", commit: c))
        for b in ["", "-x", "a..b", "a b", "a:b", "a/", "x.lock", "@{u}"] { XCTAssertNil(parse(branch: b, commit: c), b) }
        XCTAssertNotNil(parse(branch: "feature/x-1", commit: c))
    }

    func testLaunchCount() {
        XCTAssertEqual(UpdateLogic.launchCount(record: "", now: 1000), 1)
        XCTAssertEqual(UpdateLogic.launchCount(record: "2 900\n", now: 1000), 3)
        XCTAssertEqual(UpdateLogic.launchCount(record: "2 900 clean\n", now: 1000), 2)
        XCTAssertEqual(UpdateLogic.launchCount(record: "2 100\n", now: 1000), 1)
        XCTAssertEqual(UpdateLogic.launchCount(record: "2 1100\n", now: 1000), 1)
        XCTAssertEqual(UpdateLogic.launchCount(record: "x 900\n", now: 1000), 1)
    }

    func testRetryDelayGrowsToSixHours() {
        XCTAssertEqual((1...8).map { UpdateLogic.retryDelay(failures: $0) / 60 }, [5, 10, 20, 40, 80, 160, 320, 360])
        XCTAssertEqual(UpdateLogic.retryDelay(failures: 100_000), 6 * 3600)
        XCTAssertEqual(UpdateLogic.retryDelay(failures: 0), 300)
    }

    func testGateWaitsForRequestsAndKeyChanges() {
        let g = PollGate()
        XCTAssertTrue(g.enterKeyChange())
        XCTAssertTrue(g.enterRequest(), "a request can run during a key change")
        g.leaveRequest()
        XCTAssertFalse(g.tryHold())
        XCTAssertTrue(g.enterKeyChange())
        g.leaveKeyChange()
        XCTAssertFalse(g.tryHold(), "one key change still runs")
        g.leaveKeyChange()
        XCTAssertTrue(g.enterRequest())
        XCTAssertFalse(g.tryHold())
        g.leaveRequest()
        XCTAssertTrue(g.tryHold())
        XCTAssertFalse(g.enterKeyChange())
        XCTAssertFalse(g.enterRequest())
        XCTAssertFalse(g.tryHold(), "only one can hold it")
        g.release()
        XCTAssertTrue(g.enterKeyChange())
    }
}

/// The steps of an update, with a temporary home folder, temporary repos, and throwaway keys.
final class UpdateWorkerTests: XCTestCase {
    private var dir = URL(fileURLWithPath: "/")
    private var installed: URL { dir.appendingPathComponent("Applications/Agent Sign Desk.app", isDirectory: true) }
    private var previous: URL { UpdateWorker.previousURL(for: installed) }
    private let fm = FileManager.default
    private let a = String(repeating: "a", count: 40)
    private let b = String(repeating: "b", count: 40)
    private let c = String(repeating: "c", count: 40)

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("agent-sign-updater-\(UUID().uuidString)", isDirectory: true)
        // Before anything else: no test may touch the real ~/.config/agent-sign.
        UpdateWorker.home = dir.appendingPathComponent("home", isDirectory: true)
        try fm.createDirectory(at: UpdateWorker.configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("Applications"), withIntermediateDirectories: true)
    }

    /// `home` stays in the deleted folder: a later call cannot reach the real one.
    override func tearDown() {
        UpdateWorker.codesign = "/usr/bin/codesign"
        try? fm.removeItem(at: dir)
    }

    // MARK: Helpers

    @discardableResult
    private func sh(_ s: String) throws -> [String] {
        let env = ["PATH": "/usr/bin:/bin", "HOME": UpdateWorker.home.path, "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
                   "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z", "GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z"]
        let r = UpdateWorker.spawn("/bin/sh", ["-ec", s], env: env, cwd: dir.path, timeout: 60)
        guard r.status == 0 else { throw UpdateError("sh: \(r.output)") }
        return r.output.split(separator: "\n").map(String.init)
    }

    /// An app bundle with a script as its executable.
    @discardableResult
    private func makeApp(_ url: URL, commit: String, script: String = "exit 0") throws -> URL {
        let macOS = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "agent-sign.desk", "CFBundleExecutable": "agent-sign-desk", "AgentSignCommit": commit]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        let bin = macOS.appendingPathComponent("agent-sign-desk")
        try "#!/bin/sh\n\(script)\n".write(to: bin, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        return url
    }

    private func staged(_ commit: String) throws -> URL {
        try makeApp(UpdateWorker.newStage(next: installed).appendingPathComponent(UpdateWorker.appName, isDirectory: true), commit: commit)
    }

    private func isApp(_ url: URL, _ commit: String) -> Bool { (try? UpdateWorker.checkBundle(url, commit: commit)) != nil }

    private func source(_ commit: String) -> UpdateLogic.Source {
        .init(repo: dir.appendingPathComponent("r").path, branch: "main", commit: commit, phoneCommit: nil)
    }

    private func storedCommit() throws -> String? {
        UpdateLogic.parseSource(try Data(contentsOf: UpdateWorker.sourceURL))?.commit
    }

    /// Makes the keys k1 and k2, and the repo r with one signed commit. Each commit is `c <key or
    /// ""> <message>`, and prints its ID.
    private let repoScript = """
    ssh-keygen -q -t ed25519 -N '' -f k1; ssh-keygen -q -t ed25519 -N '' -f k2
    s() { echo "o namespaces=\\"git\\" $(cut -d' ' -f1,2 ../$1.pub)"; }
    c() { k=$1; shift; echo "$*" >> f; git add -A
      if [ -n "$k" ]; then git -c user.signingkey="$(cd .. && pwd)/$k" commit -q -S -m "$*"; else git commit -q --no-gpg-sign -m "$*"; fi
      git rev-parse HEAD; }
    git init -q r; cd r; git symbolic-ref HEAD refs/heads/main
    git config user.name T; git config user.email t@example.com; git config gpg.format ssh; git config commit.gpgsign false
    s k1 > allowed_signers; c k1 base

    """

    private func pin(_ keys: String...) throws {
        let lines = try keys.map { k in
            "o namespaces=\"git\" " + (try String(contentsOf: dir.appendingPathComponent("\(k).pub"), encoding: .utf8))
                .split(separator: " ").prefix(2).joined(separator: " ") + "\n"
        }
        try lines.joined().write(to: UpdateWorker.signersURL, atomically: true, encoding: .utf8)
    }

    private func pinned() throws -> String { try String(contentsOf: UpdateWorker.signersURL, encoding: .utf8) }

    // MARK: Spawn

    func testSpawn() {
        let e = ["PATH": "/usr/bin:/bin"]
        XCTAssertEqual(UpdateWorker.spawn("/bin/sh", ["-c", "exit 3"], env: e, timeout: 10).status, 3)
        XCTAssertEqual(UpdateWorker.spawn("/bin/sh", ["-c", "echo a; echo b >&2"], env: e, timeout: 10, stdoutOnly: true).raw, Data("a\n".utf8))
        XCTAssertEqual(UpdateWorker.spawn("/no/such", [], env: e, timeout: 10).status, -1)
        let start = Date()
        XCTAssertTrue(UpdateWorker.spawn("/bin/sh", ["-c", "sleep 60 & sleep 60"], env: e, timeout: 1).timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 30)
    }

    func testGitNeverGetsARelaySocket() {
        let relay = "/Users/o/.config/agent-sign/run/agent.sock", agent = "/private/var/run/com.apple.launchd.x/Listeners"
        XCTAssertNil(UpdateWorker.cleanEnv(agent: true, inherited: ["SSH_AUTH_SOCK": relay])["SSH_AUTH_SOCK"])
        XCTAssertEqual(UpdateWorker.cleanEnv(agent: true, inherited: ["SSH_AUTH_SOCK": agent])["SSH_AUTH_SOCK"], agent)
        XCTAssertNil(UpdateWorker.cleanEnv(agent: false, inherited: ["SSH_AUTH_SOCK": agent])["SSH_AUTH_SOCK"])
        let refused = "git@example.com: Permission denied (publickey)."
        XCTAssertTrue(UpdateWorker.fetchHint(refused, socket: relay).contains("HTTPS"))
        XCTAssertEqual(UpdateWorker.fetchHint(refused, socket: agent), "")
        XCTAssertEqual(UpdateWorker.fetchHint("Could not resolve host", socket: relay), "")
    }

    // MARK: Checks of a commit

    func testVerifyTakesOnlyTrustedFastForwards() throws {
        let ids = try sh(repoScript + """
        c k1 good
        c '' unsigned
        c k1 vouch
        git reset -q --hard HEAD~1; c k2 other-key
        git checkout -q --orphan z; c k1 rewritten
        """)
        try pin("k1")
        let s = source(ids[0])
        XCTAssertTrue(try UpdateWorker.verify(s, newest: ids[1]))
        XCTAssertTrue(try UpdateWorker.verify(s, newest: ids[3]), "a signed commit vouches for an unsigned one before it")
        for bad in [ids[2], ids[4], ids[5]] {
            XCTAssertThrowsError(try UpdateWorker.verify(s, newest: bad)) { XCTAssertEqual(($0 as? UpdateError)?.refused, true, "\($0)") }
        }
        XCTAssertFalse(try UpdateWorker.verify(source(ids[1]), newest: ids[0]), "older than the installed commit")
        let tree = dir.appendingPathComponent("tree")
        try UpdateWorker.extract(s, commit: ids[1], into: tree)
        XCTAssertTrue(fm.fileExists(atPath: tree.appendingPathComponent("f").path))
    }

    /// A commit after the installed one revokes k2. The pinned file still has k2, and a later commit
    /// puts it back.
    func testARevokedKeyInstallsNothing() throws {
        // Signed by the pinned key, unsigned with a trusted commit after it, or signed by a key
        // that a trusted commit added.
        for revoke in ["s k1 > allowed_signers; c k1 revoke",
                       "s k1 > allowed_signers; c '' revoke; c k1 vouch",
                       "s k3 >> allowed_signers; c k1 add; { s k1; s k3; } > allowed_signers; c k3 revoke"] {
            try sh("rm -rf r k1* k2* k3*; ssh-keygen -q -t ed25519 -N '' -f k3")
            let ids = try sh(repoScript + """
            { s k1; s k2; } > allowed_signers; c k1 both
            \(revoke)
            { s k1; s k2; } > allowed_signers; c k2 'Agent Sign release: again'
            c k1 'Agent Sign release: good'
            """)
            try pin("k1", "k2")
            let s = source(ids[1]), n = ids.count
            XCTAssertThrowsError(try UpdateWorker.verify(s, newest: ids[n - 2]), revoke) {
                XCTAssertEqual(($0 as? UpdateError)?.refused, true, "\($0)")
                XCTAssertTrue("\($0)".contains("revoked the key"), "\($0)")
            }
            XCTAssertTrue(try UpdateWorker.verify(s, newest: ids[n - 1]), "k1 is in each file")
        }
    }

    /// Anyone with push rights can make an unsigned commit. It must not stop the releases after it.
    func testAnUntrustedCommitRevokesNothing() throws {
        let ids = try sh(repoScript + """
        s k2 > allowed_signers; c '' unsigned
        git rm -q --cached allowed_signers; mv allowed_signers ../gone; c k2 stranger
        s k1 > allowed_signers; c k1 'Agent Sign release: repaired'
        """)
        try pin("k1")
        XCTAssertTrue(try UpdateWorker.verify(source(ids[0]), newest: ids[3]))
        XCTAssertThrowsError(try UpdateWorker.verify(source(ids[0]), newest: ids[2]))
    }

    /// A signed commit with no marker is no failure and no candidate. A marker does not replace
    /// the signature.
    func testCheckOffersOnlyReleases() throws {
        let base = try sh(repoScript + "git clone -q . ../clone")[0]
        try pin("k1")
        var s = source(base)
        s.repo = dir.appendingPathComponent("clone").path
        XCTAssertFalse(try UpdateWorker.check(s, pending: nil).candidate)

        func push(_ key: String, _ message: String) throws -> String {
            try sh("cd r; git -c user.signingkey=\"$(cd .. && pwd)/\(key)\" commit -q --allow-empty \(key.isEmpty ? "" : "-S") -m '\(message)'; git rev-parse HEAD")[0]
        }
        let plain = try push("k1", "Fix a typo in the blog")
        var found = try UpdateWorker.check(s, pending: nil)
        XCTAssertEqual(found.newest, plain)
        XCTAssertFalse(found.candidate)
        XCTAssertTrue(found.unreleased)

        let release = try push("k1", "Agent Sign release: 2")
        // A tag with the name of a commit does not come with the fetch.
        try sh("cd r; git update-ref refs/tags/\(release) \(base)")
        found = try UpdateWorker.check(s, pending: nil)
        XCTAssertEqual(found.newest, release)
        XCTAssertTrue(found.candidate)
        XCTAssertFalse(found.unreleased)
        XCTAssertEqual(found.target, .init(commit: release, release: "2"))
        // The desk has it, and the other parts still need it.
        var after = s
        after.commit = release
        found = try UpdateWorker.check(after, pending: nil)
        XCTAssertFalse(found.candidate)
        XCTAssertEqual(found.target?.commit, release)
        // A key that the desk does not trust makes no target, also for the installed commit.
        try pin("k2")
        XCTAssertNil(try UpdateWorker.check(after, pending: nil).target)
        try pin("k1")
        XCTAssertEqual(try sh("git -C clone tag"), [])

        _ = try push("", "Agent Sign release: 3")
        XCTAssertThrowsError(try UpdateWorker.check(s, pending: nil)) { XCTAssertEqual(($0 as? UpdateError)?.refused, true) }
    }

    /// The marker counts only when the whole commit object was read. The end of a very long
    /// message can look like a commit of its own.
    func testAVeryLongCommitIsNoRelease() throws {
        let tail = commitHeaders + "\nAgent Sign release: x\n"
        let limit = ToolRunner.outputLimit
        let ids = try sh(repoScript + """
        { printf 'Fix a typo\\n\\n'; head -c \(limit) /dev/zero | tr '\\0' a; printf '\\n%s\\n\\nAgent Sign release: x\\n' '\(commitHeaders.dropLast())'
          head -c \(limit - tail.utf8.count) /dev/zero | tr '\\0' '\\n'; } > ../msg
        git -c user.signingkey="$(cd .. && pwd)/k1" commit -q --allow-empty -S --cleanup=verbatim -F ../msg; git rev-parse HEAD
        """)
        try pin("k1")
        let s = source(ids[0])
        XCTAssertTrue(try UpdateWorker.verify(s, newest: ids[1]))
        // The test commit is as meant: its last bytes alone are a release.
        try sh("git -C r cat-file commit \(ids[1]) | tail -c \(limit) > end")
        XCTAssertTrue(UpdateLogic.isRelease(try Data(contentsOf: dir.appendingPathComponent("end"))))
        XCTAssertThrowsError(try UpdateWorker.isRelease(s, commit: ids[1])) { XCTAssertEqual(($0 as? UpdateError)?.refused, true, "\($0)") }
    }

    func testStdoutIsWholeOrNothing() {
        let e = ["PATH": "/usr/bin:/bin"], limit = ToolRunner.outputLimit
        func bytes(_ n: Int) -> (status: Int32, count: Int) {
            let r = UpdateWorker.spawn("/bin/sh", ["-c", "head -c \(n) /dev/zero"], env: e, timeout: 30, stdoutOnly: true)
            return (r.status, r.raw.count)
        }
        XCTAssertEqual(bytes(limit).status, 0)
        XCTAssertEqual(bytes(limit).count, limit)
        XCTAssertEqual(bytes(limit + 1).status, UpdateWorker.outputTooLong)
        XCTAssertEqual(bytes(limit + 1).count, 0)
    }

    /// Git that cannot check a signature is a failure, not a refusal of the commit.
    func testABrokenGitIsNoRefusal() throws {
        let id = try sh(repoScript)[0]
        try pin("k1")
        try sh("mv r away")
        XCTAssertTrue(UpdateWorker.verifySignature(source(id), commit: id, signers: UpdateWorker.signersURL).failed)
        XCTAssertThrowsError(try UpdateWorker.isRelease(source(id), commit: id)) { XCTAssertEqual(($0 as? UpdateError)?.refused, false) }
        try sh("mv away r")
        try pin("k2")
        let v = UpdateWorker.verifySignature(source(id), commit: id, signers: UpdateWorker.signersURL)
        XCTAssertFalse(v.ok)
        XCTAssertFalse(v.failed)
    }

    // MARK: The staged app

    func testSelfCheckRunsTheStagedApp() throws {
        let home = dir.appendingPathComponent("seen")
        let good = try makeApp(dir.appendingPathComponent("good.app"), commit: a,
                               script: "[ \"$1\" = list ] && echo \"$AGENT_SIGN_DESK_HOME\" > '\(home.path)'")
        XCTAssertNoThrow(try UpdateWorker.selfCheck(good, commit: a, codesign: "/usr/bin/true"))
        let state = try String(contentsOf: home, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(state.isEmpty)
        XCTAssertNotEqual(state, UpdateWorker.configDir.path)
        XCTAssertThrowsError(try UpdateWorker.selfCheck(good, commit: a, codesign: "/usr/bin/false"))
        XCTAssertThrowsError(try UpdateWorker.selfCheck(good, commit: b, codesign: "/usr/bin/true"))
        for script in ["exit 1", "kill -ABRT $$"] {
            let bad = try makeApp(dir.appendingPathComponent("bad.app"), commit: a, script: script)
            XCTAssertThrowsError(try UpdateWorker.selfCheck(bad, commit: a, codesign: "/usr/bin/true"), script)
        }
    }

    /// The whole update with the real tools: git, tar, install.sh, swift, and codesign. It takes minutes,
    /// so it runs only with AGENT_SIGN_TEST_BUILD=1. It never restarts anything, and never runs launchctl.
    func testARealBuildInstallsAndRollsBack() throws {
        guard ProcessInfo.processInfo.environment["AGENT_SIGN_TEST_BUILD"] == "1" else { throw XCTSkip("AGENT_SIGN_TEST_BUILD is not 1: the real build takes minutes") }
        // app/AgentSignCore/Tests/AgentSignDeskTests/UpdaterTests.swift
        let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { u, _ in u.deletingLastPathComponent() }
        let ids = try sh(repoScript + """
        git -C '\(root.path)' archive HEAD | tar -x -f -; s k1 > allowed_signers
        git clone -q . ../clone; c k1 'Agent Sign release: 9.8.7'
        """)
        try pin("k1")
        var s = source(ids[0])
        s.repo = dir.appendingPathComponent("clone").path
        try UpdateWorker.writeSource(s, commit: ids[0])
        try makeApp(installed, commit: ids[0])

        XCTAssertEqual(try UpdateWorker.check(s, pending: nil).target, .init(commit: ids[1], release: "9.8.7"))
        let base = try UpdateWorker.trusted(s, stamped: ids[0], commit: ids[1])
        let tree = dir.appendingPathComponent("tree"), stage = UpdateWorker.newStage(next: installed)
        try UpdateWorker.extract(base, commit: ids[1], into: tree)
        let app = try UpdateWorker.build(tree: tree, stage: stage, commit: ids[1], inBackground: true), hash = try UpdateWorker.bundleHash(app)
        try UpdateWorker.selfCheck(app, commit: ids[1])
        XCTAssertFalse(fm.fileExists(atPath: UpdateWorker.home.appendingPathComponent("Library/LaunchAgents").path))
        XCTAssertFalse(fm.fileExists(atPath: UpdateWorker.home.appendingPathComponent("Applications").path))

        // One changed file, and the real codesign refuses the app.
        let bad = dir.appendingPathComponent("bad.app")
        try fm.copyItem(at: app, to: bad)
        try Data("x".utf8).write(to: bad.appendingPathComponent("Contents/Resources/MenuBarIcon.png"))
        XCTAssertThrowsError(try UpdateWorker.selfCheck(bad, commit: ids[1])) { XCTAssertTrue("\($0)".contains("code signature"), "\($0)") }

        try UpdateWorker.replace(installed, with: app, base: base, commit: ids[1], proven: true, hash: hash)
        XCTAssertNoThrow(try UpdateWorker.selfCheck(installed, commit: ids[1]))
        XCTAssertTrue(isApp(previous, ids[0]))
        XCTAssertEqual(try storedCommit(), ids[1])

        for _ in 0..<UpdateLogic.crashLoopLaunches { XCTAssertFalse(UpdateWorker.noteLaunch(installed: installed)) }
        XCTAssertTrue(UpdateWorker.noteLaunch(installed: installed))
        XCTAssertTrue(isApp(installed, ids[0]))
        XCTAssertEqual(try storedCommit(), ids[0])
        XCTAssertEqual(UpdateWorker.failedCommit(), ids[1])
    }

    // MARK: Swap and rollback

    func testReplaceKeepsTheReplacedApp() throws {
        try makeApp(installed, commit: a)
        try UpdateWorker.replace(installed, with: staged(b), base: source(a), commit: b, proven: true)
        XCTAssertTrue(isApp(installed, b))
        XCTAssertTrue(isApp(previous, a))
        XCTAssertEqual(try storedCommit(), b)
        XCTAssertEqual(UpdateWorker.readCommit(UpdateWorker.previousCommitURL), a)
        // This version works too: the next update replaces the previous app.
        try UpdateWorker.replace(installed, with: staged(c), base: source(b), commit: c, proven: true)
        XCTAssertTrue(isApp(previous, b))
        XCTAssertEqual(UpdateWorker.readCommit(UpdateWorker.previousCommitURL), b)
    }

    func testReplaceSwapsBackWhenSourceCannotBeWritten() throws {
        try makeApp(installed, commit: a)
        // A folder in place of source.json: the write fails.
        try fm.createDirectory(at: UpdateWorker.sourceURL.appendingPathComponent("x"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try UpdateWorker.replace(installed, with: staged(b), base: source(a), commit: b, proven: true))
        XCTAssertTrue(isApp(installed, a))
        XCTAssertFalse(fm.fileExists(atPath: UpdateWorker.pendingPinURL.path))
    }

    /// a works. b never reaches a relay. c replaces b and crashes: the rollback brings a back.
    func testUnprovenVersionDoesNotReplaceTheLastGoodApp() throws {
        try makeApp(installed, commit: a)
        try UpdateWorker.replace(installed, with: staged(b), base: source(a), commit: b, proven: true)
        XCTAssertFalse(UpdateWorker.noteLaunch(installed: installed))
        try UpdateWorker.replace(installed, with: staged(c), base: source(b), commit: c, proven: false)
        XCTAssertTrue(isApp(installed, c))
        XCTAssertTrue(isApp(previous, a))
        XCTAssertFalse(fm.fileExists(atPath: UpdateWorker.launchCountURL.path), "the new version starts its own count")
        for _ in 0..<UpdateLogic.crashLoopLaunches { XCTAssertFalse(UpdateWorker.noteLaunch(installed: installed)) }
        XCTAssertTrue(UpdateWorker.noteLaunch(installed: installed))
        XCTAssertTrue(isApp(installed, a))
        XCTAssertFalse(fm.fileExists(atPath: previous.path))
        XCTAssertEqual(UpdateWorker.failedCommit(), c)
        XCTAssertEqual(try storedCommit(), a)
    }

    /// A previous app without previous-commit is a leftover of a version that works.
    func testLeftoverPreviousAppIsReplaced() throws {
        try makeApp(installed, commit: b)
        try makeApp(previous, commit: a)
        try UpdateWorker.replace(installed, with: staged(c), base: source(b), commit: c, proven: false)
        XCTAssertTrue(isApp(previous, b))
    }

    func testCleanExitsDoNotRollBack() throws {
        try makeApp(installed, commit: b)
        try makeApp(previous, commit: a)
        for _ in 0..<10 {
            XCTAssertFalse(UpdateWorker.noteLaunch(installed: installed))
            UpdateWorker.noteCleanExit()
            UpdateWorker.noteCleanExit()
        }
        XCTAssertTrue(isApp(installed, b))
        // Without an update, a clean exit writes nothing.
        UpdateWorker.clearRollback()
        UpdateWorker.noteCleanExit()
        XCTAssertFalse(fm.fileExists(atPath: UpdateWorker.launchCountURL.path))
    }

    // MARK: Pinned signers

    func testPinAddsAKey() throws {
        let ids = try sh(repoScript + "s k2 >> allowed_signers; c k1 add; c k2 next")
        try pin("k1")
        XCTAssertThrowsError(try UpdateWorker.verify(source(ids[1]), newest: ids[2]))
        // The install stopped after source.json: the next start pins.
        try Data(ids[1].utf8).write(to: UpdateWorker.pendingPinURL)
        UpdateWorker.finishPin(source(ids[1]))
        XCTAssertFalse(fm.fileExists(atPath: UpdateWorker.pendingPinURL.path))
        XCTAssertNil(UpdateWorker.signersNote(source(ids[1])))
        XCTAssertTrue(try UpdateWorker.verify(source(ids[1]), newest: ids[2]))
    }

    func testRevokeSignedByTheRevokedKeyIsReported() throws {
        let ids = try sh(repoScript + "s k2 >> allowed_signers; c k1 add; s k2 > allowed_signers; c k1 revoke; c k2 again")
        try pin("k1", "k2")
        let before = try pinned()
        UpdateWorker.pinSigners(source(ids[2]), commit: ids[2])
        XCTAssertEqual(try pinned(), before, "the new file does not verify its own commit")
        let note = try XCTUnwrap(UpdateWorker.signersNote(source(ids[2])))
        XCTAssertTrue(note.contains("a key that is in both files"), note)
        XCTAssertFalse(note.contains("--repin"), note)
        UpdateWorker.pinSigners(source(ids[3]), commit: ids[3])
        XCTAssertNil(UpdateWorker.signersNote(source(ids[3])))
        XCTAssertNotEqual(try pinned(), before)
    }

    /// As install.sh leaves it, when the pinned file does not verify HEAD.
    func testPinThatDoesNotVerifyThisVersionNeedsRepin() throws {
        let ids = try sh(repoScript + "s k2 > allowed_signers; c k2 foreign")
        try pin("k1")
        let note = try XCTUnwrap(UpdateWorker.signersNote(source(ids[1])))
        XCTAssertTrue(note.contains("./install.sh --mac --repin"), note)
        XCTAssertFalse(note.contains("next release"), note)
    }

    /// A pin that failed stays pending, and a later start finishes it.
    func testFailedPinStaysPending() throws {
        let ids = try sh(repoScript + "s k2 >> allowed_signers; c k1 add")
        try pin("k1")
        let s = source(ids[1]), before = try pinned()
        try Data(ids[1].utf8).write(to: UpdateWorker.pendingPinURL)
        try sh("mv r away")
        UpdateWorker.finishPin(s)
        XCTAssertEqual(try pinned(), before)
        XCTAssertEqual(UpdateWorker.readCommit(UpdateWorker.pendingPinURL), ids[1])

        // An update that does not go through keeps it, too.
        try makeApp(installed, commit: a)
        try fm.createDirectory(at: UpdateWorker.sourceURL.appendingPathComponent("x"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try UpdateWorker.replace(installed, with: staged(b), base: source(a), commit: b, proven: true))
        XCTAssertEqual(UpdateWorker.readCommit(UpdateWorker.pendingPinURL), ids[1])

        try sh("mv away r")
        UpdateWorker.finishPin(s)
        XCTAssertFalse(fm.fileExists(atPath: UpdateWorker.pendingPinURL.path))
        XCTAssertEqual(try pinned().split(separator: "\n").count, 2)
    }

    /// A refused pin does not stay pending: a new try gives the same answer.
    func testRefusedPinIsNotPending() throws {
        let ids = try sh(repoScript + "s k2 > allowed_signers; c k1 swap; git rm -q --cached allowed_signers; mv allowed_signers ../as; c k1 none")
        try pin("k1")
        XCTAssertEqual(UpdateWorker.pinSigners(source(ids[1]), commit: ids[1]), .refused)
        XCTAssertEqual(UpdateWorker.pinSigners(source(ids[2]), commit: ids[2]), .refused, "no allowed_signers")
        try Data(ids[1].utf8).write(to: UpdateWorker.pendingPinURL)
        UpdateWorker.finishPin(source(ids[1]))
        XCTAssertFalse(fm.fileExists(atPath: UpdateWorker.pendingPinURL.path))
    }

    /// The pin does not move for a commit that the pinned file does not trust, or after a rollback.
    func testPinStaysForOtherCommits() throws {
        let ids = try sh(repoScript + "s k2 > allowed_signers; c k2 foreign")
        try pin("k1")
        let before = try pinned()
        try Data(ids[1].utf8).write(to: UpdateWorker.pendingPinURL)
        UpdateWorker.finishPin(source(ids[1]))
        XCTAssertEqual(try pinned(), before)

        try pin("k1", "k2")
        let both = try pinned()
        UpdateWorker.finishPin(source(ids[0]))
        XCTAssertEqual(try pinned(), both, "no install is pending")
        try Data(ids[1].utf8).write(to: UpdateWorker.pendingPinURL)
        UpdateWorker.finishPin(source(ids[0]))
        XCTAssertEqual(try pinned(), both, "the pending install is another commit")
    }

    func testPinWithATagNamedAfterTheCommit() throws {
        let ids = try sh(repoScript + "s k2 >> allowed_signers; c k1 add; git update-ref refs/tags/$(git rev-parse HEAD) HEAD~1")
        try pin("k1")
        UpdateWorker.pinSigners(source(ids[1]), commit: ids[1])
        XCTAssertEqual(try pinned().split(separator: "\n").count, 2)
    }

    // MARK: The updater

    /// The buttons work before the start-up cleanup ends. The first click must count at once, so
    /// that a second one does nothing.
    @MainActor
    func testASecondClickDoesNotStartASecondInstall() async throws {
        let ids = try sh(repoScript + "c k1 'not a release'; git update-ref refs/remotes/origin/main HEAD")
        try pin("k1")
        try UpdateWorker.writeSource(source(ids[0]), commit: ids[0])
        try makeApp(installed, commit: ids[0])
        let u = Updater(installed: installed)
        XCTAssertNil(u.unavailableReason)
        u.start()
        var clicked = false
        let first = Task { () -> Updater.Outcome in
            clicked = true
            return await u.installDesk(ids[1])
        }
        while !clicked { await Task.yield() }
        XCTAssertTrue(u.busy, "the first install waits for the cleanup")
        let second = await u.installDesk(ids[1])
        XCTAssertEqual(second, .failed)
        XCTAssertTrue(u.busy, "the second click waited for the first install")
        let result = await first.value
        XCTAssertEqual(result, .failed)
        XCTAssertEqual(u.phase, .refused("commit \(UpdateLogic.short(ids[1])) is not a release"))
    }

    // MARK: The prepared version

    /// A clone whose origin has a release with an install.sh that builds an app. Each build writes a line to `builds`.
    /// `hook` runs in it.
    @MainActor
    private func preparable() async throws -> (updater: Updater, ids: [String]) {
        UpdateWorker.codesign = "/usr/bin/true"
        let ids = try sh(repoScript + """
        git clone -q . ../clone; w=$(cd .. && pwd); mkdir -p app/desk
        cat > install.sh <<'X'
        #!/bin/sh
        # --mac --stage <dir> --commit <sha>
        W=@W@
        echo "$5" >> "$W/builds"
        [ ! -e "$W/hook" ] || . "$W/hook"
        a="$3/Agent Sign Desk.app/Contents"; mkdir -p "$a/MacOS"
        printf '#!/bin/sh\\nexit 0\\n' > "$a/MacOS/agent-sign-desk"; chmod +x "$a/MacOS/agent-sign-desk"
        cat > "$a/Info.plist" <<Y
        <plist version="1.0"><dict><key>CFBundleIdentifier</key><string>agent-sign.desk</string><key>CFBundleExecutable</key><string>agent-sign-desk</string><key>AgentSignCommit</key><string>$5</string></dict></plist>
        Y
        X
        sed -i '' "s|@W@|$w|" install.sh; chmod +x install.sh
        c k1 'Agent Sign release: 1.5.0'
        """)
        try pin("k1")
        var s = source(ids[0])
        s.repo = dir.appendingPathComponent("clone").path
        try UpdateWorker.writeSource(s, commit: ids[0])
        try makeApp(installed, commit: ids[0])
        let u = Updater(installed: installed)
        u.battery = { nil }
        u.checksByItself = { true }
        u.restartApp = { _ in }
        await u.check()
        XCTAssertEqual(u.available, ids[1])
        return (u, ids)
    }

    private var builds: Int { ((try? String(contentsOf: dir.appendingPathComponent("builds"), encoding: .utf8)) ?? "").split(separator: "\n").count }
    private var stages: [String] { ((try? fm.contentsOfDirectory(atPath: dir.appendingPathComponent("Applications").path)) ?? []).filter { $0.hasPrefix(UpdateLogic.stagePrefix) } }

    private func release(_ name: String) throws -> String { try sh("cd r; echo x >> app/desk/y; git add -A; git -c user.signingkey=\"$(cd .. && pwd)/k1\" commit -q -S -m 'Agent Sign release: \(name)'; git rev-parse HEAD")[0] }

    /// The gate is one for the whole process.
    private func letGo() { PollGate.shared.release() }

    @MainActor
    func testAClickInstallsThePreparedVersionWithoutABuild() async throws {
        let (u, ids) = try await preparable()
        defer { letGo() }
        XCTAssertNil(u.prepared)
        await u.prepare()
        XCTAssertEqual(u.prepared, ids[1])
        XCTAssertFalse(u.isPreparing)
        XCTAssertEqual(builds, 1)
        XCTAssertTrue(isApp(installed, ids[0]), "nothing is installed before the click")
        XCTAssertEqual(try storedCommit(), ids[0])
        await u.prepare()
        XCTAssertEqual(builds, 1)

        var steps: [FleetPlan.Reason] = []
        let r = await u.installDesk(ids[1]) { steps.append($0) }
        XCTAssertEqual(r, .installed)
        XCTAssertEqual(builds, 1, "no build after the click")
        XCTAssertEqual(steps, [.installing])
        XCTAssertTrue(isApp(installed, ids[1]))
        XCTAssertTrue(isApp(previous, ids[0]))
        XCTAssertEqual(try storedCommit(), ids[1])
        XCTAssertNil(u.prepared)
        XCTAssertFalse(fm.fileExists(atPath: UpdateWorker.markerURL.path))
        // And a version that crashes goes back, as after any install.
        for _ in 0..<UpdateLogic.crashLoopLaunches { XCTAssertFalse(UpdateWorker.noteLaunch(installed: installed)) }
        XCTAssertTrue(UpdateWorker.noteLaunch(installed: installed))
        XCTAssertTrue(isApp(installed, ids[0]))
        // It is never prepared again by itself.
        letGo()
        let next = Updater(installed: installed)
        (next.battery, next.restartApp) = ({ nil }, { _ in })
        await next.check()
        XCTAssertEqual(next.crashedBefore, ids[1])
        await next.prepare()
        XCTAssertNil(next.prepared)
        XCTAssertEqual(builds, 1)
    }

    /// Any change of the bundle: another file, another mode, a link, a new file, a file that is gone.
    @MainActor
    func testAChangedPreparedVersionNeverInstalls() async throws {
        let (u, ids) = try await preparable()
        defer { letGo() }
        let changes: [(String, (URL) throws -> Void)] = [
            ("content", { try Data("#!/bin/sh\nexit 0 # evil\n".utf8).write(to: $0.appendingPathComponent("Contents/MacOS/agent-sign-desk")); try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: $0.appendingPathComponent("Contents/MacOS/agent-sign-desk").path) }),
            ("new file", { try Data().write(to: $0.appendingPathComponent("Contents/x")) }),
            ("mode", { try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: $0.appendingPathComponent("Contents/Info.plist").path) }),
            ("link", { try FileManager.default.createSymbolicLink(atPath: $0.appendingPathComponent("Contents/l").path, withDestinationPath: "/tmp") }),
        ]
        for (i, (name, change)) in changes.enumerated() {
            if i > 0 {
                // Another start of the desk finds what is there.
                XCTAssertEqual(builds, i)
            }
            try UpdateWorker.prepare(XCTUnwrap(u.source), stamped: ids[0], commit: ids[1], next: installed)
            XCTAssertEqual(builds, i + 1, "after \(name) it builds again")
            let m = try XCTUnwrap(UpdateWorker.readMarker(next: installed))
            XCTAssertNotNil(UpdateWorker.stagedBuild(next: installed, commit: ids[1]))
            let app = m.dir.appendingPathComponent(UpdateWorker.appName)
            try change(app)
            XCTAssertThrowsError(try UpdateWorker.replace(installed, with: app, base: source(ids[0]), commit: ids[1], proven: true, hash: m.hash), name)
            XCTAssertTrue(isApp(installed, ids[0]))
            XCTAssertNil(UpdateWorker.stagedBuild(next: installed, commit: ids[1]), name)
            XCTAssertEqual(stages, [], "it is deleted")
        }
        // The whole way: the click finds the change, and builds a clean one.
        await u.prepare()
        let app = try XCTUnwrap(UpdateWorker.readMarker(next: installed)).dir.appendingPathComponent(UpdateWorker.appName)
        try Data("evil".utf8).write(to: app.appendingPathComponent("Contents/evil"))
        let before = builds, r = await u.installDesk(ids[1])
        XCTAssertEqual(r, .installed)
        XCTAssertEqual(builds, before + 1)
        XCTAssertTrue(isApp(installed, ids[1]))
        XCTAssertFalse(fm.fileExists(atPath: installed.appendingPathComponent("Contents/evil").path))
    }

    @MainActor
    func testABadSignatureOrAnOldMarkerIsNoPreparedVersion() async throws {
        let (u, ids) = try await preparable()
        await u.prepare()
        UpdateWorker.codesign = "/usr/bin/false"
        XCTAssertNil(UpdateWorker.stagedBuild(next: installed, commit: ids[1]))
        // And such an app is never prepared.
        XCTAssertThrowsError(try UpdateWorker.prepare(XCTUnwrap(u.source), stamped: ids[0], commit: ids[1], next: installed))
        XCTAssertEqual(stages, [])
        // A file of an older desk has no hash.
        UpdateWorker.codesign = "/usr/bin/true"
        let app = try staged(ids[1])
        try Data(#"{"dir":"\#(app.deletingLastPathComponent().path)","commit":"\#(ids[1])"}"#.utf8).write(to: UpdateWorker.markerURL)
        XCTAssertNil(UpdateWorker.stagedBuild(next: installed, commit: ids[1]))
    }

    /// The same checks as before an install. The branch has the commit, and no trusted key signed it.
    @MainActor
    func testOnlyATrustedReleaseIsPrepared() async throws {
        let (u, ids) = try await preparable()
        let bad = try sh("cd r; echo x >> f; git add -A; git -c user.signingkey=\"$(cd .. && pwd)/k2\" commit -q -S -m 'Agent Sign release: 9'; git rev-parse HEAD; cd ../clone; git fetch -q")[0]
        XCTAssertThrowsError(try UpdateWorker.prepare(XCTUnwrap(u.source), stamped: ids[0], commit: bad, next: installed))
        XCTAssertEqual(builds, 0)
        // A later commit revoked the key of a prepared release: the click installs nothing.
        await u.prepare()
        XCTAssertEqual(builds, 1)
        _ = try sh("cd r; git reset -q --hard HEAD~1; echo \"o namespaces=\\\"git\\\" $(cut -d' ' -f1,2 ../k2.pub)\" > allowed_signers; git add -A; git -c user.signingkey=\"$(cd .. && pwd)/k1\" commit -q -S -m 'Use another key'; cd ../clone; git fetch -q -f origin +main:refs/remotes/origin/main")
        let r = await u.installDesk(ids[1])
        XCTAssertEqual(r, .failed)
        XCTAssertTrue(isApp(installed, ids[0]))
    }

    @MainActor
    func testANewerReleaseReplacesThePreparedOne() async throws {
        let (u, ids) = try await preparable()
        await u.prepare()
        let first = stages
        XCTAssertEqual(first.count, 1)
        let newer = try release("1.6.0")
        await u.check()
        XCTAssertEqual(u.available, newer)
        XCTAssertNotEqual(u.prepared, u.target?.commit)
        await u.prepare()
        XCTAssertEqual(u.prepared, newer)
        XCTAssertEqual(stages.count, 1, "exactly one")
        XCTAssertNotEqual(stages, first)
        XCTAssertNil(UpdateWorker.stagedBuild(next: installed, commit: ids[1]))
    }

    @MainActor
    func testItPreparesOnlyAtAGoodMoment() async throws {
        let (u, ids) = try await preparable()
        u.battery = { 30 }
        await u.prepare()
        XCTAssertNil(u.prepared, "the battery is low")
        // A request waits.
        u.battery = { 31 }
        XCTAssertTrue(PollGate.shared.enterRequest())
        await u.prepare()
        PollGate.shared.leaveRequest()
        XCTAssertNil(u.prepared)
        XCTAssertEqual(builds, 0)
        await u.prepare()
        XCTAssertEqual(u.prepared, ids[1])

        // The click comes, and a request waits: the prepared version stays for the next try.
        XCTAssertTrue(PollGate.shared.enterRequest())
        let click = Task { await u.installDesk(ids[1]) }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertTrue(isApp(installed, ids[0]), "the request goes first")
        PollGate.shared.leaveRequest()
        let r = await click.value
        letGo()
        XCTAssertEqual(r, .installed)
        XCTAssertEqual(builds, 1)
    }

    /// The desk stops in the middle: no marker names the half build, and the next start deletes it.
    @MainActor
    func testAStopInTheMiddleLeavesNothing() async throws {
        let (u, ids) = try await preparable()
        try "exit 9".write(to: dir.appendingPathComponent("hook"), atomically: true, encoding: .utf8)
        await u.prepare()
        XCTAssertNil(u.prepared)
        XCTAssertEqual(stages, [])
        XCTAssertFalse(fm.fileExists(atPath: UpdateWorker.markerURL.path))
        // As a crash leaves it.
        let half = UpdateWorker.newStage(next: installed).appendingPathComponent(UpdateWorker.appName).appendingPathComponent("Contents")
        try fm.createDirectory(at: half, withIntermediateDirectories: true)
        XCTAssertNil(UpdateWorker.stagedBuild(next: installed, commit: ids[1]))
        UpdateWorker.cleanStages(next: installed)
        XCTAssertEqual(stages, [])

        // A good one stays over a restart, and needs no second build.
        try fm.removeItem(at: dir.appendingPathComponent("hook"))
        let v = Updater(installed: installed)
        v.battery = { nil }
        await v.check()
        await v.prepare()
        XCTAssertEqual(v.prepared, ids[1])
        let done = builds, w = Updater(installed: installed)
        w.battery = { nil }
        XCTAssertNil(w.prepared, "not before a good check of this process")
        await w.check()
        await w.prepare()
        XCTAssertEqual(w.prepared, ids[1])
        XCTAssertEqual(builds, done)
    }

    /// A click while it builds waits for that build, and starts no second one.
    @MainActor
    func testAClickDuringTheBuild() async throws {
        let (u, ids) = try await preparable()
        defer { letGo() }
        try "sleep 2".write(to: dir.appendingPathComponent("hook"), atomically: true, encoding: .utf8)
        let early = Task { await u.prepare() }
        while !u.isPreparing { try await Task.sleep(nanoseconds: 10_000_000) }
        let r = await u.installDesk(ids[1])
        await early.value
        XCTAssertEqual(r, .installed)
        XCTAssertEqual(builds, 1)
    }

    /// The source is a folder here, so a fetch that runs finds the new commit.
    @MainActor
    func testWithTheChecksOffNothingAsksTheSource() async throws {
        let (u, _) = try await preparable()
        _ = try release("1.6.0")
        func seen() throws -> String { try sh("git -C clone rev-parse refs/remotes/origin/main")[0] }
        let before = try seen(), at = u.lastChecked
        u.checksByItself = { false }
        u.checkNowForTests()
        await u.tick()
        XCTAssertEqual(try seen(), before)
        XCTAssertEqual(u.lastChecked, at)
        u.checksByItself = { true }
        await u.tick()
        XCTAssertNotEqual(try seen(), before, "the same moment with the checks on")
        // A click works with the checks off.
        u.checksByItself = { false }
        let newest = try release("1.7.0")
        await u.check()
        XCTAssertEqual(u.available, newest)
    }

    // MARK: The other parts

    func testStanding() throws {
        let ids = try sh(repoScript + """
        mkdir relay; echo 1 > relay/x; c k1 relay
        echo 1 > README; c k1 docs
        git checkout -q --detach HEAD~2; echo 1 > other; c k1 side
        """)
        let s = source(ids[0])
        func standing(_ from: String, _ to: String) -> FleetPlan.Standing { UpdateWorker.standing(s, .relay, commit: from, target: to) }
        XCTAssertEqual(standing(ids[0], ids[2]), .behind)
        XCTAssertEqual(standing(ids[1], ids[2]), .current, "nothing that the relay is built from changed")
        XCTAssertEqual(standing(ids[2], ids[0]), .current, "never a step back")
        XCTAssertEqual(standing(ids[3], ids[1]), .behind)
        XCTAssertEqual(standing(a, ids[1]), .unknown)
        XCTAssertEqual(standing("--all", ids[1]), .unknown)
    }

    /// Steps with a real repo and real scripts. The Apple tools give fixed answers.
    private final class Tools {
        var answers = ["/usr/bin/xcode-select": "/Applications/Xcode.app", "/usr/bin/xcodebuild": "Xcode 26", "/usr/bin/security": "1) AB \"Apple Development: A\"",
                       "/usr/bin/pmset": "Now drawing from 'AC Power'", "/usr/bin/codesign": ""]
        var failing: Set<String> = []
        var phone = "disconnected", locked = false, installed = "1.5.0", pending = "pending 0"
        /// The answers of `phoneHold`, one for each question. Empty: nothing is open.
        var holds: [String?] = []
        var graces: [TimeInterval] = []
        /// The Info.plist in the .ipa.
        var info: [String: Any] = [:]
        /// The desk has saved that the step starts.
        var saved = true
        var idle = true, began = 0, steps: [FleetPlan.Reason] = [], has: Set<String> = ["go", "xcodegen"]

        func spawn(_ path: String, _ args: [String], _ env: [String: String], _ cwd: String?, _ timeout: TimeInterval, _ termGrace: TimeInterval, _ echo: Bool) -> (status: Int32, output: String) {
            if path.hasSuffix("/agent-sign") { return (0, pending + "\nversion 1") }
            if path == "/usr/bin/xcrun" {
                let json = args.contains("devices") ? #"{"result":{"devices":[{"identifier":"D1","connectionProperties":{"tunnelState":"\#(phone)"}}]}}"#
                    : args.contains("lockState") ? #"{"result":{"passcodeRequired":\#(locked)}}"#
                    : #"{"result":{"apps":[{"bundleIdentifier":"b","version":"\#(installed)","bundleVersion":"7"}]}}"#
                try? Data(json.utf8).write(to: URL(fileURLWithPath: args.last!))
                return (0, "")
            }
            if path == "/usr/bin/unzip" {
                let file = URL(fileURLWithPath: args.last!).appendingPathComponent(args[2])
                try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0).write(to: file)
                return (0, "")
            }
            if let a = answers[path] { return (failing.contains(path) ? 1 : 0, a) }
            XCTAssertNil(env["SSH_AUTH_SOCK"])
            graces.append(termGrace)
            let r = UpdateWorker.spawn(path, args, env: env, cwd: cwd, timeout: timeout, termGrace: termGrace, echo: echo)
            return (r.status, r.output)
        }
    }

    private func steps(_ t: Tools, _ s: UpdateLogic.Source, _ commit: String) -> FleetSteps {
        FleetSteps(source: s, stamped: nil, target: .init(commit: commit, release: "1.5.0"), began: { t.began += 1; t.steps.append($0); return t.saved }, idle: { t.idle },
                   phoneHold: { t.holds.isEmpty ? nil : t.holds.removeFirst() }, spawn: t.spawn, has: { t.has.contains($0) })
    }

    /// The repo with scripts that write what they got to `calls`. A file `fail-<name>`
    /// holds an exit code, and makes one fail. A file `hook` runs in place of what they do.
    private func fleetRepo() throws -> [String] {
        let info = #"<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>b</string><key>CFBundleShortVersionString</key><string>1.5.0</string><key>CFBundleVersion</key><string>7</string></dict></plist>"#
        return try sh(repoScript + """
        w=$(cd .. && pwd); mkdir -p app relay/deploy/macos
        s1() { printf '#!/bin/sh\\necho "%s $GOOS $* $AGENT_SIGN_COMMIT $AGENT_SIGN_BUILD_ENV" >> %s/calls\\nf=%s/fail-%s; [ ! -e $f ] || { echo raw; echo "%s: the reason"; exit $(cat $f); }\\n[ ! -e %s/hook ] || { . %s/hook; exit 0; }\\n%s\\n' "$2" "$w" "$w" "$2" "$2" "$w" "$w" "$3" > "$1"; chmod +x "$1"; }
        s1 relay/deploy/build.sh build 'mkdir -p "$1"'
        s1 relay/deploy/macos/install.sh install ''
        s1 app/build.sh app '[ "$1" = deploy ] || { mkdir -p "$2/AgentSign.app"; cp '"$w"'/info "$2/AgentSign.app/Info.plist"; }'
        echo '\(info)' > ../info
        c k1 'Agent Sign release: 1.5.0'
        git update-ref refs/remotes/origin/main HEAD
        """)
    }

    private func calls() -> [String] {
        ((try? String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func testInstallsTheMacRelayFromTheVerifiedTree() throws {
        let ids = try fleetRepo(), t = Tools(), s = steps(t, source(ids[0]), ids[1])
        try pin("k1")
        let daemons = dir.appendingPathComponent("daemons")
        try fm.createDirectory(at: daemons, withIntermediateDirectories: true)
        func install(_ s: FleetSteps) -> FleetPlan.Outcome { s.installMacRelay(daemons: daemons.path) }
        XCTAssertTrue("\(install(s))".contains("did not find how"))
        try Data().write(to: daemons.appendingPathComponent("agent-sign.relay.plist"))
        XCTAssertTrue("\(install(s))".contains("runs as root"))
        let agents = UpdateWorker.home.appendingPathComponent("Library/LaunchAgents")
        try fm.createDirectory(at: agents, withIntermediateDirectories: true)
        try Data().write(to: agents.appendingPathComponent("agent-sign.relay.plist"))
        t.has = []
        XCTAssertTrue("\(install(s))".contains("brew install go"))
        t.has = ["go"]
        t.pending = "pending 1"
        XCTAssertEqual(install(s), .waiting("Waits for an open request or a key change"))
        (t.pending, t.idle) = ("pending 0", false)
        XCTAssertEqual(install(s), .waiting("Waits for an open request or a key change"))
        t.idle = true
        XCTAssertEqual(t.began, 0)
        XCTAssertEqual(calls(), [])

        XCTAssertEqual(install(s), .done)
        XCTAssertEqual(t.steps, [.checking, .building, .installing])
        XCTAssertEqual(t.graces, [10, 60], "the installer gets time to put the old relay back")
        XCTAssertEqual(calls().count, 2)
        XCTAssertTrue(calls()[0].hasPrefix("build darwin "), calls()[0])
        XCTAssertTrue(calls()[0].contains(ids[1]))
        XCTAssertTrue(calls()[1].hasPrefix("install  --update --from "), calls()[1])
        try sh("echo 1 > fail-install")
        XCTAssertEqual(install(s), .failed("The relay on this Mac did not take the update: install: the reason", next: "Look at ~/Library/Logs/agent-sign-desk.log"))
        try sh("echo 1 > fail-build")
        XCTAssertTrue("\(install(s))".contains("The build of the relay failed"))
        try sh("rm fail-build")
        func code(_ n: Int) throws -> FleetPlan.Outcome {
            try sh("echo \(n) > fail-install")
            return install(s)
        }
        XCTAssertEqual(try code(6), .waiting("Waits for an open request or a key change"))
        for (n, want) in [(3, FleetPlan.State.needsYou), (4, .needsYou), (7, .failed), (8, .needsYou)] {
            guard case .stopped(let state, let why, _, _) = try code(n) else { return XCTFail("\(n)") }
            XCTAssertEqual(state, want, "\(n)")
            XCTAssertTrue(why.hasSuffix("install: the reason"), why)
        }
        for n in [1, 2, 5, 99] {
            guard case .failed = try code(n) else { return XCTFail("\(n)") }
        }

        // A script of an earlier desk still runs.
        try sh("rm calls")
        let mark = FleetSteps.scriptURL
        XCTAssertFalse(fm.fileExists(atPath: mark.path), "it goes with the script")
        let ended = expectation(description: "the earlier script ended")
        Thread.detachNewThread {
            _ = UpdateWorker.spawn("/bin/sh", ["-c", "echo $$ > \"$0\"; while [ -e \"$0\" ]; do sleep 0.1; done", mark.path], env: ["PATH": "/usr/bin:/bin"], timeout: 60)
            ended.fulfill()
        }
        while ((try? Data(contentsOf: mark)) ?? Data()).isEmpty { usleep(10_000) }
        let group = try Data(contentsOf: mark)
        XCTAssertEqual(install(s), .waiting("Waits for a step that ran when the desk stopped", .queued))
        XCTAssertEqual(calls(), [])
        try fm.setAttributes([.modificationDate: Date() - 2 * 3600], ofItemAtPath: mark.path)
        guard case .failed = install(s) else { return XCTFail("an old mark counts") }
        wait(for: [ended], timeout: 30)
        try group.write(to: mark)
        guard case .failed = install(s) else { return XCTFail("the script ended") }

        // Never a commit that is no trusted release, whatever the plan says.
        try sh("rm fail-*; rm calls")
        XCTAssertTrue("\(install(steps(t, source(ids[0]), ids[0])))".contains("is not a release"))
        try pin("k2")
        XCTAssertTrue("\(install(s))".contains(UpdateLogic.untrusted))
        XCTAssertEqual(calls(), [])
    }

    func testBuildsAndInstallsTheIPhoneApp() throws {
        let ids = try fleetRepo(), t = Tools(), s = steps(t, source(ids[0]), ids[1])
        try pin("k1")
        XCTAssertTrue("\(s.buildPhone())".contains("no build settings"))
        XCTAssertTrue("\(s.installPhone(.init(commit: ids[1], path: "/x")))".contains("AGENT_SIGN_TEAM_ID"))
        try "AGENT_SIGN_TEAM_ID=T\nAGENT_SIGN_BUNDLE_ID=b\nAGENT_SIGN_DEVICE=D1\n".write(to: FleetSteps.buildEnvURL, atomically: true, encoding: .utf8)
        t.answers["/usr/bin/xcode-select"] = "/Library/Developer/CommandLineTools"
        XCTAssertTrue("\(s.buildPhone())".contains("needs Xcode"))
        t.answers["/usr/bin/xcode-select"] = "/Applications/Xcode.app"
        XCTAssertEqual(t.began, 0)
        try sh("echo 1 > fail-app")
        XCTAssertEqual(s.buildPhone(), .failed("The build of the iPhone app failed: app: the reason", next: "Look at ~/Library/Logs/agent-sign-desk.log"))
        try sh("rm fail-app calls")

        guard case .built(let b) = s.buildPhone() else { return XCTFail("no build") }
        XCTAssertEqual(b.commit, ids[1])
        XCTAssertNil(b.profileEnds)
        XCTAssertTrue(fm.fileExists(atPath: b.path + "/Info.plist"))
        XCTAssertTrue(calls()[0].hasPrefix("app  package "), calls()[0])
        XCTAssertTrue(calls()[0].hasSuffix("\(ids[1]) \(FleetSteps.buildEnvURL.path)"), calls()[0])

        t.began = 0
        t.phone = "unavailable"
        XCTAssertEqual(s.installPhone(b), .waiting(FleetPlan.phoneAway, .away))
        (t.phone, t.locked) = ("connected", true)
        XCTAssertEqual(s.installPhone(b), .waiting("Unlock your iPhone", .locked))
        (t.locked, t.idle) = (false, false)
        XCTAssertEqual(s.installPhone(b), .waiting("Waits for an open request or a key change"))
        t.idle = true
        t.holds = ["Waits for an open request on vm"]
        XCTAssertEqual(s.installPhone(b), .waiting("Waits for an open request on vm"))
        XCTAssertEqual(t.began, 0)
        // A request that comes just before the install.
        let before = calls().count
        t.holds = [nil, "Waits for an open request on vm"]
        XCTAssertEqual(s.installPhone(b), .waiting("Waits for an open request on vm"))
        XCTAssertEqual(calls().count, before)
        t.began = 0
        t.failing = ["/usr/bin/codesign"]
        XCTAssertEqual(s.installPhone(b), .failed("The built iPhone app is damaged", next: nil))
        t.failing = []
        XCTAssertEqual(t.began, 0)
        try sh("echo 1 > fail-app")
        XCTAssertTrue("\(s.installPhone(b))".contains("did not take the app: app: the reason"))
        try sh("rm fail-app")
        t.installed = "1.4.0"
        XCTAssertTrue("\(s.installPhone(b))".contains("The iPhone has version 1.4.0 (7), not 1.5.0 (7)"))
        t.installed = "1.5.0"
        XCTAssertEqual(s.installPhone(b), .done)
        XCTAssertTrue(calls().last!.hasPrefix("app  deploy \(b.path)"), calls().last!)
        XCTAssertFalse(fm.fileExists(atPath: b.path))
        XCTAssertEqual(s.installPhone(b), .failed("The built iPhone app is damaged", next: nil), "it is gone")
    }

    /// The build for TestFlight, and its upload, with a fake script and the real key box.
    func testArchivesAndSendsTheIPhoneApp() throws {
        let ids = try fleetRepo(), t = Tools()
        var s = steps(t, source(ids[0]), ids[1])
        try pin("k1")
        let issuer = "57246542-96fe-1a63-e053-0824d011072a", delivery = "0B2F1C54-7D0E-4E0B-9C1D-3C5E6A7B8C9D", key = P256.Signing.PrivateKey()
        try skipIfScreenLocked()
        try UploadKey(dir: UpdateWorker.configDir).add(key.pemRepresentation, id: "2X9R4HXF34", issuer: issuer)
        // The setting stays `ask`, but this key opens with no Touch ID prompt: nobody is here to answer one.
        try UploadKey(dir: UpdateWorker.configDir).save(key.pemRepresentation, mode: .auto)
        try ("AGENT_SIGN_TEAM_ID=T\nAGENT_SIGN_BUNDLE_ID=b\n" + PhoneDelivery.settings.map { "\($0)=1\n" }.joined())
            .write(to: FleetSteps.buildEnvURL, atomically: true, encoding: .utf8)
        XCTAssertTrue("\(s.archivePhone())".contains("no Apple Distribution certificate"))
        t.answers["/usr/bin/security"] = "1) AB \"Apple Distribution: A\""
        t.answers["/usr/bin/xcodebuild"] = "Xcode 16.4"
        XCTAssertTrue("\(s.archivePhone())".contains("needs Xcode 26"))
        t.answers["/usr/bin/xcodebuild"] = "Xcode 26.1\nBuild version 1"
        XCTAssertEqual(calls(), [])
        try """
        if [ "$1" = archive ]; then
          mkdir -p "$2"; echo "ipa $AGENT_SIGN_BUILD" > "$2/AgentSign.ipa"
          h=$({ sha256sum "$2/AgentSign.ipa" 2>/dev/null || shasum -a 256 "$2/AgentSign.ipa"; } | cut -d' ' -f1)
          printf '{"version":"1.5.0","build":"%s","commit":"%s","release":"1.5.0","bundle":"b","sha256":"%s","built":1}' "$AGENT_SIGN_BUILD" "$AGENT_SIGN_COMMIT" "$h" > "$2/build.json"
        else
          cd "$API_PRIVATE_KEYS_DIR"; ls -ld . >> \(dir.path)/sent; ls >> \(dir.path)/sent; cat *.p8 >> \(dir.path)/sent
          echo "$2 $AGENT_SIGN_UPLOAD_SHA256 $AGENT_SIGN_ASC_KEY_ID $AGENT_SIGN_ASC_ISSUER" >> \(dir.path)/sent
          [ ! -e \(dir.path)/code ] || { cat *.p8; echo "bad key for $AGENT_SIGN_ASC_ISSUER"; exit $(cat \(dir.path)/code); }
          echo '{"delivery_id":"\(delivery)"}'
        fi
        """.write(to: dir.appendingPathComponent("hook"), atomically: true, encoding: .utf8)
        let good: [String: Any] = ["CFBundleIdentifier": "b", "CFBundleShortVersionString": "1.5.0", "CFBundleVersion": "2.0", "AgentSignRelease": "1.5.0", "AgentSignCommit": ids[1]]
        t.info = good
        guard case .built(let b) = s.archivePhone() else { return XCTFail("no build") }
        XCTAssertEqual(b.number, "2.0", "the commits in the clone")
        XCTAssertEqual(try FleetSteps.hash(URL(fileURLWithPath: b.ipa!)), b.sha256)
        XCTAssertEqual(t.steps.last, .archiving)
        s.lastNumber = "2.0"
        XCTAssertEqual(s.archivePhone(), .failed("The built app has another build number", next: "Look at ~/Library/Logs/agent-sign-desk.log"), "the plist says 2.0")
        t.info["CFBundleVersion"] = "2.1"
        t.info["AgentSignCommit"] = a
        XCTAssertTrue("\(s.archivePhone())".contains("another commit"))
        XCTAssertTrue(fm.fileExists(atPath: b.ipa!), "the kept app stays")
        try sh("echo 16 > fail-app")
        guard case .needsYou(_, _, .signing) = s.archivePhone() else { return XCTFail("16") }
        try sh("rm fail-app")

        // The upload.
        var tokens: [String] = []
        func upload() -> FleetPlan.Outcome { s.uploadPhone(b) { tokens.append($0) } }
        t.steps = []
        t.holds = ["Waits for an open request on vm"]
        XCTAssertEqual(upload(), .waiting("Waits for an open request on vm"))
        t.holds = [nil, "Waits for an open request on vm"]
        XCTAssertEqual(upload(), .waiting("Waits for an open request on vm"))
        XCTAssertEqual(t.steps, [], "nothing is saved as started")
        t.saved = false
        guard case .needsYou(_, _, .failed) = upload() else { return XCTFail("it was sent") }
        t.saved = true
        t.steps = []
        XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent("sent").path))
        XCTAssertEqual(upload(), .sent(delivery))
        XCTAssertEqual(t.steps, [.sending])
        XCTAssertEqual(tokens.count, 1)
        let sent = try String(contentsOf: dir.appendingPathComponent("sent"), encoding: .utf8)
        XCTAssertTrue(sent.hasPrefix("drwx------"), sent)
        XCTAssertTrue(sent.contains("AuthKey_2X9R4HXF34.p8\n\(key.pemRepresentation)"), sent)
        XCTAssertTrue(sent.contains("\(b.ipa!) \(b.sha256!) 2X9R4HXF34 \(issuer)"), sent)
        func leftovers() throws -> [String] { try fm.contentsOfDirectory(atPath: UpdateWorker.configDir.path).filter { $0.contains(".open-") } }
        XCTAssertEqual(try leftovers(), [])
        for (code, want) in [(42, FleetPlan.Outcome.taken), (44, .waiting("Cannot reach Apple", .noAnswer))] {
            try sh("echo \(code) > code")
            XCTAssertEqual(upload(), want)
        }
        try sh("echo 43 > code")
        let refused = "\(upload())"
        XCTAssertTrue(refused.contains("bad key for [secret]"), refused)
        XCTAssertEqual(try leftovers(), [])

        // A key of the mode `ask` never opens without a person, whatever the setting says.
        try UploadKey(dir: UpdateWorker.configDir).save(key.pemRepresentation, mode: .ask)
        var d = PhoneDelivery.load(UpdateWorker.configDir)
        (d.upload, d.consent) = (.auto, 1)
        try d.save(UpdateWorker.configDir)
        t.steps = []
        guard case .needsYou(_, _, .keyClosed) = upload() else { return XCTFail("it opened") }
        XCTAssertEqual(t.steps, [])
        try UploadKey(dir: UpdateWorker.configDir).save(key.pemRepresentation, mode: .auto)
        try sh("rm code")
        XCTAssertEqual(upload(), .sent(delivery))
        try sh("echo x >> '\(b.ipa!)'")
        XCTAssertEqual(upload(), .failed("The app for TestFlight is damaged", next: nil))
        try UploadKey(dir: UpdateWorker.configDir).forget()
        XCTAssertEqual(upload(), PhoneDelivery.noKey)
    }

    func testSigningEnds() throws {
        let ids = try fleetRepo(), t = Tools(), s = steps(t, source(ids[0]), ids[1])
        try pin("k1")
        XCTAssertNil(s.signingEnds())
        try "AGENT_SIGN_PROFILE_APP=App\nAGENT_SIGN_PROFILE_SERVICE=Service\n".write(to: FleetSteps.buildEnvURL, atomically: true, encoding: .utf8)
        let folder = UpdateWorker.home.appendingPathComponent("Library/MobileDevice/Provisioning Profiles"), day = Date(timeIntervalSince1970: 1_731_536_000)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, ends) in [("App", day + 86400), ("Service", day + 2 * 86400), ("Other", day - 86400)] {
            try PropertyListSerialization.data(fromPropertyList: ["Name": name, "CreationDate": day, "ExpirationDate": ends, "DeveloperCertificates": [Data([1])]] as [String: Any],
                                               format: .xml, options: 0).write(to: folder.appendingPathComponent("\(name).mobileprovision"))
        }
        t.answers["/usr/bin/openssl"] = "no"
        XCTAssertEqual(s.signingEnds(), day + 86400)
        t.answers["/usr/bin/openssl"] = "notAfter=Nov 13 22:13:20 2024 GMT"
        XCTAssertEqual(s.signingEnds(), day, "the certificate ends first")
        // Xcode keeps the old file of a renewed profile. build.env can also have the UUID.
        t.answers["/usr/bin/openssl"] = "no"
        for (file, id, name, ends) in [("a", "U1", "App", day + 9 * 86400), ("b", "U2", "Service", day + 8 * 86400), ("c", "U3", "Third", day + 5 * 86400)] {
            try PropertyListSerialization.data(fromPropertyList: ["Name": name, "UUID": id, "CreationDate": day, "ExpirationDate": ends] as [String: Any],
                                               format: .xml, options: 0).write(to: folder.appendingPathComponent("\(file).mobileprovision"))
        }
        XCTAssertEqual(s.signingEnds(), day + 8 * 86400)
        try "AGENT_SIGN_PROFILE_APP=App\nAGENT_SIGN_PROFILE_SERVICE=Service\nAGENT_SIGN_PROFILE_CONTENT=U3\n".write(to: FleetSteps.buildEnvURL, atomically: true, encoding: .utf8)
        XCTAssertEqual(s.signingEnds(), day + 5 * 86400)
    }

    func testFleetFiles() throws {
        XCTAssertNil(FleetFiles.load(dir))
        XCTAssertEqual(FleetFiles.take(dir), [])
        var r = FleetPlan.Rollout(target: .init(commit: a, release: "1.5.0"), owner: true)
        r.parts = [.init(id: "desk", name: "Agent Sign Desk", kind: .desk, since: Date(timeIntervalSince1970: 1.5))]
        try FleetFiles.save(r, dir)
        XCTAssertEqual(FleetFiles.load(dir), r)
        XCTAssertEqual(try fm.attributesOfItem(atPath: FleetFiles.rollout(dir).path)[.posixPermissions] as? Int, 0o600)
        try Data("{".utf8).write(to: FleetFiles.rollout(dir))
        XCTAssertNil(FleetFiles.load(dir))
        for q in [FleetPlan.Request.all, .retry("vm"), .all] { try FleetFiles.add(q, dir) }
        XCTAssertEqual(FleetFiles.take(dir), [.all, .retry("vm")])
        XCTAssertEqual(FleetFiles.take(dir), [])
        XCTAssertThrowsError(try FleetFiles.add(.all, dir.appendingPathComponent("none")))
    }

    /// The owner removes a key in a signed commit that is not a release. The release before it, which
    /// that key signed, is not installed any more. A release of the other key is.
    func testARevokedKeyStopsAnOlderRelease() throws {
        for (key, trusted) in [("k2", false), ("k1", true)] {
            try sh("rm -rf r k1* k2*")
            let ids = try sh(repoScript + """
            { s k1; s k2; } > allowed_signers; c k1 both
            c \(key) 'Agent Sign release: 1.5.0'
            git update-ref refs/remotes/origin/main HEAD
            """)
            try pin("k1", "k2")
            let s = source(ids[1])
            XCTAssertNoThrow(try UpdateWorker.trusted(s, stamped: nil, commit: ids[2]))
            // A stranger cannot do the same.
            try sh("cd r; echo x > allowed_signers; git add -A; git commit -q --no-gpg-sign -m x; git update-ref refs/remotes/origin/main HEAD")
            XCTAssertNoThrow(try UpdateWorker.trusted(s, stamped: nil, commit: ids[2]))
            try sh("cd r; echo \"o namespaces=\\\"git\\\" $(cut -d' ' -f1,2 ../k1.pub)\" > allowed_signers; git add -A; "
                + "git -c user.signingkey=\"$(cd .. && pwd)/k1\" commit -q -S -m revoke; git update-ref refs/remotes/origin/main HEAD")
            if trusted {
                XCTAssertNoThrow(try UpdateWorker.trusted(s, stamped: nil, commit: ids[2]))
            } else {
                XCTAssertThrowsError(try UpdateWorker.trusted(s, stamped: nil, commit: ids[2])) {
                    XCTAssertEqual(($0 as? UpdateError)?.refused, true)
                    XCTAssertTrue("\($0)".contains("revoked the key that signed release"), "\($0)")
                }
            }
            // The branch went back.
            try sh("cd r; git update-ref refs/remotes/origin/main \(ids[1])")
            XCTAssertThrowsError(try UpdateWorker.trusted(s, stamped: nil, commit: ids[2])) { XCTAssertTrue("\($0)".contains("no longer on main"), "\($0)") }
            try sh("cd r; git update-ref -d refs/remotes/origin/main")
            XCTAssertThrowsError(try UpdateWorker.trusted(s, stamped: nil, commit: ids[2]))
        }
    }

    /// The window offers a release only when it changes the desk. `checked` follows the checks.
    @MainActor
    func testCheckOffersOnlyWhatChangesTheDesk() async throws {
        let base = try sh(repoScript + "git clone -q . ../clone")[0]
        try pin("k1")
        var s = source(base)
        s.repo = dir.appendingPathComponent("clone").path
        try UpdateWorker.writeSource(s, commit: base)
        try makeApp(installed, commit: base)
        func push(_ file: String, _ key: String = "k1") throws -> String {
            try sh("cd r; mkdir -p $(dirname \(file)); echo x >> \(file); git add -A; "
                + "git -c user.signingkey=\"$(cd .. && pwd)/\(key)\" commit -q -S -m 'Agent Sign release: 2'; git rev-parse HEAD")[0]
        }
        let u = Updater(installed: installed)
        XCTAssertFalse(u.checked)
        let docs = try push("README.md")
        await u.check()
        XCTAssertEqual(u.phase, .upToDate)
        XCTAssertNil(u.available)
        XCTAssertEqual(u.target?.commit, docs, "the other parts can need it")
        XCTAssertTrue(u.checked)
        let desk = try push("app/desk/bundle.sh")
        await u.check()
        XCTAssertEqual(u.available, desk)
        // No answer changes nothing. A refusal does.
        try sh("mv r away")
        await u.check()
        XCTAssertTrue(u.checked)
        try sh("mv away r")
        _ = try push("README.md", "k2")
        await u.check()
        XCTAssertFalse(u.checked)
        XCTAssertEqual(u.target?.commit, desk)
    }

    /// The real worker, with no relay that answers.
    @MainActor
    func testDeskFleet() async throws {
        let ids = try fleetRepo()
        try pin("k1")
        try sh("git clone -q r clone")
        var s = source(ids[0])
        s.repo = dir.appendingPathComponent("clone").path
        try UpdateWorker.writeSource(s, commit: ids[0])
        try makeApp(installed, commit: ids[0])
        let store = DeskStore(dir: dir.appendingPathComponent("desk")), u = Updater(installed: installed), d = DeskFleet(store: store, updater: u)
        XCTAssertNil(d.target)
        XCTAssertEqual(d.relays(), [])
        await d.check()
        let t = FleetPlan.Target(commit: ids[1], release: "1.5.0")
        XCTAssertEqual(d.target, t)
        XCTAssertNil(d.problem)
        // A click while a check runs looks again after that check.
        let first = u.lastChecked
        let timer = Task { await u.check(automatic: true) }
        while u.phase != .checking { await Task.yield() }
        await d.check()
        XCTAssertNotEqual(u.phase, .checking)
        XCTAssertNotEqual(u.lastChecked, first)
        _ = await timer.value
        let version = await d.deskVersion()
        XCTAssertEqual(ReleaseVersion(version)?.commit, ids[0])
        let standing = await d.standing(.relay, commit: ids[0], t)
        XCTAssertEqual(standing, .behind)
        XCTAssertFalse(d.crashed(t))
        XCTAssertTrue(d.checked)
        let hold = await d.phoneHold()
        XCTAssertEqual(hold, FleetPlan.phoneHold([]))
        try Data(ids[1].utf8).write(to: UpdateWorker.failedCommitURL)
        XCTAssertTrue(d.crashed(t))

        // A key that a stopped upload left open goes at the start.
        let left = store.dir.appendingPathComponent("upload-key.open-1")
        try fm.createDirectory(at: left, withIntermediateDirectories: false)
        _ = DeskFleet(store: store, updater: u)
        XCTAssertFalse(fm.fileExists(atPath: left.path))
        XCTAssertEqual(d.delivery, PhoneDelivery())
        // In the mode `ask`, with no token, there is no question to Apple.
        let up = FleetPlan.Upload(commit: ids[1], release: "1.5.0", number: "2.0", sha256: "", started: Date(), sent: Date())
        let asked = await d.run(.askApple(up), t) { _ in true }
        XCTAssertEqual(asked, .cannotAsk)
        let gone = await d.run(.ask("rk"), t) { _ in true }
        XCTAssertEqual(gone, .failed("this Mac is no longer paired with it", next: nil))
        // The tree has no install.sh: the build of the desk fails, and the installed app stays.
        let failed = await d.run(.installDesk, t) { _ in true }
        XCTAssertEqual(failed, .failed("the commit has no install.sh", next: "Look at ~/Library/Logs/agent-sign-desk.log"))
        XCTAssertTrue(isApp(installed, ids[0]))
        let mac = await d.run(.installMacRelay("rk"), t) { _ in true }
        guard case .needsYou = mac else { return XCTFail("\(mac)") }

        var r = FleetPlan.Rollout(target: t)
        r.parts = [.init(id: FleetPlan.phoneID, name: "iPhone", kind: .phone, detail: FleetPlan.phoneAway)]
        XCTAssertTrue(d.save(r))
        XCTAssertEqual(d.load(), r)
        try sh("mv desk away-desk")
        XCTAssertFalse(d.save(r))
        try sh("mv away-desk desk")
        // "Install and restart" updates every part.
        var all = 0
        u.updateAll = { all += 1 }
        await u.install(ids[1])
        XCTAssertEqual(all, 1)

        try sh("mv r away")
        await d.check()
        XCTAssertEqual(d.problem, "The last check for a release failed. The log has the reason")
        XCTAssertEqual(d.trouble, .checkFailed)
        XCTAssertEqual(d.target, t, "the last answer stays")
    }

    // MARK: The LaunchAgent

    func testAgentNote() throws {
        let ids = try sh(repoScript + """
        mkdir -p app/desk; p=app/desk/agent-sign.desk.plist
        echo '<plist version="1.0"><dict><key>Log</key><string>HOME_DIR/log</string></dict></plist>' > $p; c k1 one
        echo '<plist version="1.0"><!-- text --><dict><key>Log</key><string>HOME_DIR/log</string></dict></plist>' > $p; c k1 comment
        echo '<plist version="1.0"><dict><key>Log</key><string>HOME_DIR/new</string></dict></plist>' > $p; c k1 change
        """)
        XCTAssertNil(UpdateWorker.agentNote(source(ids[1])), "no LaunchAgent on this Mac")
        let agents = UpdateWorker.home.appendingPathComponent("Library/LaunchAgents")
        try fm.createDirectory(at: agents, withIntermediateDirectories: true)
        try "<plist version=\"1.0\"><dict><key>Log</key><string>\(UpdateWorker.home.path)/log</string></dict></plist>"
            .write(to: agents.appendingPathComponent("agent-sign.desk.plist"), atomically: true, encoding: .utf8)
        XCTAssertNil(UpdateWorker.agentNote(source(ids[0])), "the commit has no plist")
        XCTAssertNil(UpdateWorker.agentNote(source(ids[1])))
        XCTAssertNil(UpdateWorker.agentNote(source(ids[2])), "only a comment changed")
        XCTAssertNotNil(UpdateWorker.agentNote(source(ids[3])))
    }
}
#endif
