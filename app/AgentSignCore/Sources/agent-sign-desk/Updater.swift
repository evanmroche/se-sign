import Foundation
import AgentSignCore
import AgentSignDeskUI
#if os(macOS)
import AppKit
import CryptoKit
#endif

/// The pure parts of the updater: source.json, commits, branches, and what a check found.
/// Foundation only, so they build on Linux too.
enum UpdateLogic {
    /// ~/.config/agent-sign/desk/source.json, which install.sh writes.
    struct Source: Codable, Equatable {
        var repo: String
        var branch: String
        var commit: String
        var phoneCommit: String?

        enum CodingKeys: String, CodingKey {
            case repo, branch, commit
            case phoneCommit = "phone_commit"
        }
    }

    enum Decision: Equatable {
        case upToDate
        /// This process installed a commit: only a restart is left.
        case restartPending
        /// The newest commit differs from the installed one: check it, then offer it.
        case candidate
    }

    /// The start of each stage folder's name, next to the app. Each attempt adds a random part.
    static let stagePrefix = ".agent-sign-desk-staged-"
    /// Quick launches of an updated app that crashed before it reached a relay. The next quick
    /// launch rolls back, so the count is `crashLoopLaunches + 1` at the rollback.
    static let crashLoopLaunches = 3
    /// A launch less than this many seconds after the one before counts as a quick launch.
    static let quickLaunch: TimeInterval = 300
    static let untrusted = "Newest commit is not signed by a trusted key"
    /// The start of a release commit's subject. The approval card shows the subject, so the
    /// owner sees that a signature releases Agent Sign.
    static let releasePrefix = "Agent Sign release: "
    /// The first and the longest wait after an automatic check that failed.
    static let retryInterval: TimeInterval = 5 * 60
    static let maxRetryInterval: TimeInterval = 6 * 3600

    /// A full commit ID: 40 (SHA-1) or 64 (SHA-256) lower-case hex digits.
    static func isCommit(_ s: String) -> Bool {
        (s.count == 40 || s.count == 64) && s.allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// A plain branch name that git accepts and that cannot pass for an option.
    static func isBranch(_ s: String) -> Bool {
        guard !s.isEmpty, s.count <= 200, s != "@", !s.hasPrefix("-"), !s.hasPrefix("."), !s.hasPrefix("/"),
              !s.hasSuffix("/"), !s.hasSuffix("."), !s.hasSuffix(".lock"),
              !s.contains(".."), !s.contains("//"), !s.contains("/."), !s.contains("@{") else { return false }
        let bad = Set(" ~^:?*[\\")
        return s.unicodeScalars.allSatisfy { $0.isASCII && $0.value > 0x20 && $0.value != 0x7f }
            && !s.contains(where: bad.contains)
    }

    /// source.json, checked. nil: not JSON, or a field is wrong.
    static func parseSource(_ data: Data) -> Source? {
        guard let s = try? JSONDecoder().decode(Source.self, from: data),
              s.repo.hasPrefix("/"), !s.repo.contains("\0"), isBranch(s.branch), isCommit(s.commit)
        else { return nil }
        if let p = s.phoneCommit, !isCommit(p) { return nil }
        return s
    }

    static func decide(installed: String, pending: String?, newest: String) -> Decision {
        if pending != nil { return .restartPending }
        return newest == installed ? .upToDate : .candidate
    }

    static func short(_ commit: String) -> String { String(commit.prefix(7)) }

    /// True when the raw commit object `object` is a release: its subject, as the approval card
    /// shows it, starts with `releasePrefix` and has text after it.
    static func isRelease(_ object: Data) -> Bool { releaseName(object) != nil }

    /// The release number of the raw commit object `object`, as relay/deploy/version.sh takes it: the
    /// first word after `releasePrefix`. Empty: a release with no number. nil: not a release.
    static func releaseName(_ object: Data) -> String? {
        guard let o = GitObject(object), !o.isTag, o.subject.hasPrefix(releasePrefix),
              let word = o.subject.dropFirst(releasePrefix.count).split(whereSeparator: \.isWhitespace).first else { return nil }
        let ok = word.first.map { "0123456789".contains($0) } == true && word.count <= 32
            && word.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
        return ok ? String(word) : ""
    }

    /// The wait after `failures` automatic checks in a row that failed: 5 minutes, then twice
    /// as long each time, up to 6 hours.
    static func retryDelay(failures: Int) -> TimeInterval {
        min(maxRetryInterval, retryInterval * pow(2, Double(max(0, min(failures, 20) - 1))))
    }

    /// The launch count for this launch. `record` is the launch-count file of the launch before:
    /// "<count> <unix time>", and "clean" after it when that launch ended with a clean exit. A
    /// quick launch adds 1 to that count, but not after a clean exit. Any other launch starts at 1.
    static func launchCount(record: String, now: TimeInterval) -> Int {
        let parts = record.split(whereSeparator: \.isWhitespace)
        let clean = parts.count == 3 && parts[2] == "clean"
        guard parts.count == 2 || clean, let n = Int(parts[0]), n > 0, let t = TimeInterval(parts[1]),
              now >= t, now - t < quickLaunch else { return 1 }
        return clean ? n : n + 1
    }

    /// A commit stamp in Info.plist (AgentSignCommit): 7 to 64 lower-case hex digits.
    static func isStamp(_ s: String) -> Bool {
        s.count >= 7 && s.count <= 64 && s.allSatisfy { "0123456789abcdef".contains($0) }
    }

    /// True when the stamp of a bundle names `commit`: a valid stamp that starts the commit.
    static func stampMatches(_ stamped: String, commit: String) -> Bool {
        isStamp(stamped) && commit.hasPrefix(stamped)
    }

    /// "Version 1.2.0" for a numbered build. Else "Commit abc1234", from source.json.
    static func label(version: String, commit: String?) -> String {
        if !version.isEmpty, version != "0.0.0" { return "Version \(version)" }
        if let commit { return "Commit \(short(commit))" }
        return "Built from source"
    }
}

struct UpdateError: Error, CustomStringConvertible {
    let description: String
    /// True: a check refused the commit (not signed, rewritten). False: a step failed.
    let refused: Bool
    /// The history of the branch was rewritten. It is refused too.
    let rewritten: Bool
    init(_ s: String, refused: Bool = false, rewritten: Bool = false) {
        description = s
        self.refused = refused || rewritten
        self.rewritten = rewritten
    }

    static func text(_ e: Error) -> String { (e as? UpdateError)?.description ?? e.localizedDescription }
}

#if os(macOS)
/// Lets an update replace the app only while the desk works on no request: no approval card is
/// open then, and nothing is being signed or answered. A poll or a key sync can still run: a
/// restart does no harm to those. The gate also waits for a key change, because a restart in the
/// middle can leave a key on the YubiKey that keys.json does not name. Requests and key changes
/// can run side by side. The desk, the key changes, and the updater share it. Thread-safe.
final class PollGate: @unchecked Sendable {
    static let shared = PollGate()
    private let lock = NSLock()
    private var working = false
    private var keyChanges = 0
    private var held = false

    /// Before the first look at a request, when the desk works on no other. The desk also asks before
    /// it starts polls, and leaves as soon as they have started. False: the updater holds the gate,
    /// so start nothing.
    func enterRequest() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if held { return false }
        working = true
        return true
    }

    /// After the answer to the last request.
    func leaveRequest() {
        lock.lock(); defer { lock.unlock() }
        working = false
    }

    /// Before a key change. False: the updater holds the gate, refuse the key change.
    func enterKeyChange() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if held { return false }
        keyChanges += 1
        return true
    }

    func leaveKeyChange() {
        lock.lock(); defer { lock.unlock() }
        keyChanges -= 1
    }

    /// False: the desk works on a request, or a key change runs.
    var isIdle: Bool {
        lock.lock(); defer { lock.unlock() }
        return !working && keyChanges == 0
    }

    /// For the updater. False: the desk works on a request, a key change is running, or the gate is
    /// held already.
    func tryHold() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if held || working || keyChanges > 0 { return false }
        held = true
        return true
    }

    func release() {
        lock.lock(); defer { lock.unlock() }
        held = false
    }
}

/// The blocking steps of an update: run them off the main thread.
enum UpdateWorker {
    static let bundleID = "agent-sign.desk"
    static let appName = "Agent Sign Desk.app"
    static let gitPath = "/usr/bin/git"
    static let toolPath = "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin:/usr/local/go/bin"
    static let buildTimeout: TimeInterval = 30 * 60

    /// The home folder. Only a test changes it, before it calls anything here.
    static var home = FileManager.default.homeDirectoryForCurrentUser
    static var configDir: URL { home.appendingPathComponent(".config/agent-sign/desk", isDirectory: true) }
    static var sourceURL: URL { configDir.appendingPathComponent("source.json") }
    /// The pinned allowed-signers file. Never the one in the repo.
    static var signersURL: URL { configDir.appendingPathComponent("allowed_signers") }

    static func log(_ s: String) { print("update: \(s)") }

    /// source.json and the pinned signers. The reason is set when updates cannot work.
    static func loadSource() -> (source: UpdateLogic.Source?, reason: String?) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else { return (nil, "Install with ./install.sh to turn on updates.") }
        guard let data = try? Data(contentsOf: sourceURL), let s = UpdateLogic.parseSource(data) else {
            return (nil, "source.json is not valid. Install with ./install.sh to turn on updates.")
        }
        guard fm.fileExists(atPath: signersURL.path) else {
            return (s, "The pinned allowed_signers is missing. Install with ./install.sh to turn on updates.")
        }
        return (s, nil)
    }

    /// The status of a `stdoutOnly` tool that wrote more than `ToolRunner.outputLimit`.
    static let outputTooLong: Int32 = -2

    /// Runs a tool with no input. After `timeout`, it stops the tool and its children: SIGTERM, so
    /// that git can delete its lock files, and SIGKILL `termGrace` seconds later. `echo`: copy the output to the
    /// log as it comes, and return only its tail. `stdoutOnly`: stderr goes to /dev/null, and `raw`
    /// holds all of stdout as it came, not trimmed. More than `ToolRunner.outputLimit` bytes give
    /// the status `outputTooLong` and no `raw`: a caller that parses the output never gets a part
    /// of it.
    static func spawn(_ path: String, _ args: [String], env: [String: String], cwd: String? = nil,
                      timeout: TimeInterval, termGrace: TimeInterval = 10, echo: Bool = false,
                      stdoutOnly: Bool = false) -> (status: Int32, output: String, timedOut: Bool, raw: Data) {
        let r = ToolRunner.run(path, args, env: env, cwd: cwd, timeout: timeout, termGrace: termGrace, stderr: !stdoutOnly,
                               limit: echo ? 8192 : ToolRunner.outputLimit, echo: echo)
        if let why = r.startError { return (-1, why, false, Data()) }
        let text = String(decoding: r.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if r.timedOut { return (-1, "timed out after \(Int(timeout)) s. \(text)", true, r.output) }
        if r.signal != 0 { return (-1, "stopped by signal \(r.signal). \(text)", false, r.output) }
        if stdoutOnly, r.isCut { return (outputTooLong, "more than \(ToolRunner.outputLimit) bytes of output", false, Data()) }
        return (r.code, text, false, r.output)
    }

    /// Runs a tool with no input, and returns its status and its output (stdout and stderr).
    /// `env` nil: the desk's environment.
    static func run(_ path: String, _ args: [String], env: [String: String]? = nil,
                    timeout: TimeInterval = 120) -> (status: Int32, output: String) {
        let r = spawn(path, args, env: env ?? ProcessInfo.processInfo.environment, timeout: timeout)
        return (r.status, r.output)
    }

    /// Stops `p` after `timeout`: SIGTERM, then SIGKILL 10 s later. Cancel it when `p` exits.
    static func watchdog(_ p: Process, timeout: TimeInterval) -> DispatchWorkItem {
        let pid = p.processIdentifier
        let w = DispatchWorkItem {
            guard p.isRunning else { return }
            p.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                if p.isRunning { kill(pid, SIGKILL) }
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: w)
        return w
    }

    /// A small environment: no inherited secrets. SSH_AUTH_SOCK only for git, so a fetch over SSH
    /// works. Never a relay's socket (agent-sign-mac on): each check would then ask the owner to
    /// approve a login that nobody started.
    static func cleanEnv(agent: Bool, inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var e = ["PATH": toolPath, "HOME": home.path]
        let useAgent = agent && !isRelaySocket(inherited["SSH_AUTH_SOCK"] ?? "")
        for k in ["TMPDIR", "USER", "LOGNAME"] + (useAgent ? ["SSH_AUTH_SOCK"] : []) {
            if let v = inherited[k], !v.isEmpty { e[k] = v }
        }
        return e
    }

    /// No global or system git config: no filters, autocrlf, or LFS from there.
    static let isolatedConfig = ["-c", "core.autocrlf=false", "-c", "core.fsmonitor=false"]

    static func gitEnv(isolated: Bool) -> [String: String] {
        var env = cleanEnv(agent: !isolated)
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        if isolated {
            env["GIT_CONFIG_GLOBAL"] = "/dev/null"
            env["GIT_CONFIG_NOSYSTEM"] = "1"
            env["GIT_NO_REPLACE_OBJECTS"] = "1"
        }
        return env
    }

    /// `isolated` false: the owner's git config and ssh-agent, for a fetch that needs credentials.
    static func git(_ s: UpdateLogic.Source, _ args: [String], timeout: TimeInterval = 120,
                    isolated: Bool = true) -> (status: Int32, output: String) {
        let pre = ["-C", s.repo] + (isolated ? isolatedConfig : [])
        return run(gitPath, pre + args, env: gitEnv(isolated: isolated), timeout: timeout)
    }

    /// Fetches the branch. Returns the newest commit of origin/<branch>.
    static func fetch(_ s: UpdateLogic.Source) throws -> String {
        let spec = "+refs/heads/\(s.branch):refs/remotes/origin/\(s.branch)"
        // No tags: a tag with the name of a commit makes git warn about each use of that commit.
        let f = git(s, ["fetch", "--quiet", "--no-tags", "origin", spec], timeout: 5 * 60, isolated: false)
        guard f.status == 0 else { throw UpdateError("git fetch failed: \(f.output)\(fetchHint(f.output))") }
        let r = git(s, ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(s.branch)^{commit}"])
        guard r.status == 0, UpdateLogic.isCommit(r.output) else {
            throw UpdateError("cannot read origin/\(s.branch): \(r.output)")
        }
        return r.output
    }

    /// The advice for a fetch that the remote refused because SSH had no key to offer. The
    /// updater does not use a relay's agent socket.
    static func fetchHint(_ output: String, socket: String = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"] ?? "") -> String {
        guard output.contains("Permission denied"), isRelaySocket(socket) else { return "" }
        return ". Updates do not ask Agent Sign for an SSH login. Use an HTTPS remote for the clone"
    }

    /// The source with the commit of the installed app as its base. When the app's stamp does
    /// not start source.json's commit, the stamp wins: `git rev-parse <stamp>^{commit}`.
    static func base(_ s: UpdateLogic.Source, stamped: String?) throws -> UpdateLogic.Source {
        guard let stamped, UpdateLogic.isStamp(stamped), !s.commit.hasPrefix(stamped) else { return s }
        let r = git(s, ["rev-parse", "--verify", "--quiet", "\(stamped)^{commit}"])
        guard r.status == 0, UpdateLogic.isCommit(r.output), r.output.hasPrefix(stamped) else {
            throw UpdateError("cannot find the installed app's commit \(stamped) in \(s.repo)")
        }
        log("source.json names \(s.commit), the installed app is \(r.output): the app's commit is the base")
        var b = s
        b.commit = r.output
        return b
    }

    /// True: `newest` is a fast-forward of the installed commit and is signed by a key in the
    /// pinned allowed_signers, and no commit between them revoked that key. False: `newest` is older than the installed commit. Else it throws.
    static func verify(_ s: UpdateLogic.Source, newest: String) throws -> Bool {
        guard UpdateLogic.isCommit(newest) else { throw UpdateError("bad commit \(newest)") }
        let a = git(s, ["merge-base", "--is-ancestor", s.commit, newest])
        if a.status == 1 {
            let b = git(s, ["merge-base", "--is-ancestor", newest, s.commit])
            if b.status == 0 {
                log("the installed commit \(s.commit) is newer than origin/\(s.branch) \(newest)")
                return false
            }
            throw UpdateError("\(s.branch) was rewritten: \(UpdateLogic.short(s.commit)) is not an ancestor of "
                              + UpdateLogic.short(newest), rewritten: true)
        }
        guard a.status == 0 else { throw UpdateError("git merge-base failed: \(a.output)") }
        log("fast-forward ok: \(s.commit)..\(newest)")
        let v = verifySignature(s, commit: newest, signers: signersURL)
        guard !v.failed else { throw UpdateError("git verify-commit failed: \(v.output)") }
        guard v.ok else {
            log("verify-commit \(newest) refused: \(v.output)")
            throw UpdateError(UpdateLogic.untrusted, refused: true)
        }
        log("signature ok: \(v.output)")
        if let c = try revocation(s, of: newest) {
            log("\(c) revoked the key that signed \(newest)")
            throw UpdateError("Commit \(UpdateLogic.short(c)) revoked the key that signed the newest commit", refused: true)
        }
        return true
    }

    /// A commit after the installed one can revoke a key, and the pinned file does not know that
    /// yet. Returns a trusted commit on the way to `newest` whose allowed_signers does not hold the
    /// key that signed `newest`, or nil.
    ///
    /// Trusted: signed by a key in the pinned file, or in the allowed_signers of a trusted commit
    /// before it. A commit that nobody trusted signed can be from anyone with push rights. It must
    /// not count, or it could stop all later updates.
    ///
    /// `tip`: the newest commit of the branch, when `newest` is an older one. The commits after
    /// `newest` count too.
    static func revocation(_ s: UpdateLogic.Source, of newest: String, tip: String? = nil) throws -> String? {
        func commits(_ args: [String]) throws -> [String] {
            let r = gitRaw(s, ["rev-list", "--topo-order", "--reverse"] + args)
            guard r.status == 0 else { throw UpdateError("git rev-list failed (\(r.status))") }
            return String(decoding: r.raw, as: UTF8.self).split(separator: "\n").map(String.init).filter { $0 != newest }
        }
        func signed(_ commit: String, by signers: URL) throws -> Bool {
            let v = verifySignature(s, commit: commit, signers: signers)
            guard !v.failed else { throw UpdateError("git verify-commit failed: \(v.output)") }
            return v.ok
        }
        let range = "\(s.commit)..\(tip ?? newest)"
        let changes = try commits(["--full-history", range, "--", "allowed_signers"])
        guard !changes.isEmpty else { return nil }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-sign-desk-signers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        // Each different allowed_signers, and whether it holds the key that signed `newest`. A
        // commit with no plain file counts as one with an empty file: it holds no key.
        var known: [Data: (file: URL, holds: Bool)] = [:]
        func signersFile(_ commit: String) throws -> (file: URL, holds: Bool) {
            let content = try signers(s, commit: commit) ?? Data()
            if let k = known[content] { return k }
            let file = dir.appendingPathComponent("\(known.count)")
            try content.write(to: file)
            let k = (file: file, holds: try signed(newest, by: file))
            known[content] = k
            return k
        }
        // The usual case: no change removes the key.
        guard try changes.contains(where: { try !signersFile($0).holds }) else { return nil }
        // Every commit counts now, oldest first: a trusted commit also vouches for a change in an
        // unsigned commit before it.
        var trusted = [signersURL]
        for c in try commits([range]) {
            guard try trusted.contains(where: { try signed(c, by: $0) }) else { continue }
            let f = try signersFile(c)
            if !f.holds { return c }
            if !trusted.contains(f.file) { trusted.append(f.file) }
        }
        return nil
    }

    /// True when `commit` is a release (`UpdateLogic.isRelease`). It throws when it cannot read
    /// the commit, and it refuses a commit object that is too long to read in full.
    static func isRelease(_ s: UpdateLogic.Source, commit: String) throws -> Bool { try releaseName(s, commit: commit) != nil }

    /// `UpdateLogic.releaseName` of `commit`. It throws as `isRelease` does.
    static func releaseName(_ s: UpdateLogic.Source, commit: String) throws -> String? {
        let c = gitRaw(s, ["cat-file", "commit", commit])
        guard c.status != outputTooLong else {
            throw UpdateError("The message of commit \(UpdateLogic.short(commit)) is too long to check", refused: true)
        }
        guard c.status == 0 else { throw UpdateError("cannot read commit \(commit)") }
        return UpdateLogic.releaseName(c.raw)
    }

    /// The stdout of an isolated git, as it is: no stderr, and no trimming. Too much of it gives
    /// the status `outputTooLong`.
    static func gitRaw(_ s: UpdateLogic.Source, _ args: [String]) -> (status: Int32, raw: Data) {
        let r = spawn(gitPath, ["-C", s.repo] + isolatedConfig + args, env: gitEnv(isolated: true),
                      timeout: 120, stdoutOnly: true)
        return (r.status, r.raw)
    }

    /// The content of the plain file `path` in `commit`. nil: no such plain file, or it is longer
    /// than `ToolRunner.outputLimit`. It throws when git fails.
    static func file(_ s: UpdateLogic.Source, commit: String, path: String) throws -> Data? {
        let t = gitRaw(s, ["ls-tree", commit, "--", path])
        guard t.status == 0 else { throw UpdateError("cannot list \(path) in \(commit) (\(t.status))") }
        guard t.raw.starts(with: Data("100644 blob ".utf8)) else { return nil }
        let b = gitRaw(s, ["cat-file", "blob", "\(commit):\(path)"])
        guard b.status != outputTooLong else { return nil }
        guard b.status == 0 else { throw UpdateError("cannot read \(path) in \(commit) (\(b.status))") }
        return b.raw
    }

    /// `git verify-commit` against `signers` only. An SSH signature only: the other formats run
    /// /usr/bin/false. minTrustLevel=fully: a valid signature of a key that is not in the file fails.
    /// `failed`: git did not finish the check (a timeout, a signal, a git error), so it is no answer.
    static func verifySignature(_ s: UpdateLogic.Source, commit: String,
                                signers: URL) -> (ok: Bool, failed: Bool, output: String) {
        let v = git(s, ["-c", "gpg.format=ssh",
                        "-c", "gpg.ssh.allowedSignersFile=\(signers.path)",
                        "-c", "gpg.ssh.program=/usr/bin/ssh-keygen",
                        "-c", "gpg.program=/usr/bin/false",
                        "-c", "gpg.openpgp.program=/usr/bin/false",
                        "-c", "gpg.x509.program=/usr/bin/false",
                        "-c", "gpg.minTrustLevel=fully",
                        "verify-commit", commit])
        let ok = v.status == 0 && v.output.contains("Good \"git\" signature for ")
        // verify-commit exits with 1 when it refuses the commit.
        return (ok, v.status != 0 && v.status != 1, "(\(v.status)) \(v.output)")
    }

    /// True: one of `paths` differs between the two commits. nil: unknown.
    static func changed(_ s: UpdateLogic.Source, from: String, to: String, paths: [String]) -> Bool? {
        let d = git(s, ["diff", "--quiet", "--no-ext-diff", "--no-textconv", from, to, "--"] + paths)
        switch d.status {
        case 0: return false
        case 1: return true
        default:
            log("cannot compare \(from) with \(to): \(d.output)")
            return nil
        }
    }

    /// What a check found.
    struct Found {
        let newest: String
        /// `newest`, when it is a release that a trusted key signed.
        let target: FleetPlan.Target?
        /// True: `newest` passed every check and can be installed.
        let candidate: Bool
        /// True: `newest` passed every other check, but its subject does not mark a release.
        let unreleased: Bool
    }

    static func check(_ s: UpdateLogic.Source, pending: String?) throws -> Found {
        let newest = try fetch(s)
        func target() throws -> FleetPlan.Target? {
            try releaseName(s, commit: newest).map { .init(commit: newest, release: $0.isEmpty ? UpdateLogic.short(newest) : $0) }
        }
        switch UpdateLogic.decide(installed: s.commit, pending: pending, newest: newest) {
        case .upToDate, .restartPending:
            // The owner can install any commit by hand. One that is not a release is no failure.
            let t = (try? verify(s, newest: newest)) == true ? try target() : nil
            return Found(newest: newest, target: t, candidate: false, unreleased: false)
        case .candidate:
            let ok = try verify(s, newest: newest)
            let t = ok ? try target() : nil
            return Found(newest: newest, target: t, candidate: t != nil, unreleased: ok && t == nil)
        }
    }

    /// Checks `commit` again: a trusted release that is not older than the installed commit, that is
    /// still on the branch, and whose key no later commit revoked. Returns
    /// the source with the installed app's commit as its base. Each build starts with this.
    static func trusted(_ s: UpdateLogic.Source, stamped: String?, commit: String) throws -> UpdateLogic.Source {
        let short = UpdateLogic.short(commit)
        let b = try base(s, stamped: stamped)
        guard try verify(b, newest: commit) else { throw UpdateError("commit \(short) is older than the installed commit") }
        guard try isRelease(b, commit: commit) else { throw UpdateError("commit \(short) is not a release", refused: true) }
        // The branch can be ahead, with a commit that is not a release and revokes a key.
        let tip = git(s, ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(s.branch)^{commit}"])
        guard tip.status == 0, UpdateLogic.isCommit(tip.output) else { throw UpdateError("cannot read origin/\(s.branch): \(tip.output)") }
        let on = git(s, ["merge-base", "--is-ancestor", commit, tip.output])
        guard on.status == 0 || on.status == 1 else { throw UpdateError("git merge-base failed: \(on.output)") }
        guard on.status == 0 else { throw UpdateError("Release \(short) is no longer on \(s.branch)", refused: true) }
        if let c = try revocation(b, of: commit, tip: tip.output) {
            throw UpdateError("Commit \(UpdateLogic.short(c)) revoked the key that signed release \(short)", refused: true)
        }
        return b
    }

    /// `git archive <commit>` into `tree`, through tar. Never the owner's working tree.
    static func extract(_ s: UpdateLogic.Source, commit: String, into tree: URL) throws {
        try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: false)
        let env = gitEnv(isolated: true)
        let g = Process()
        g.executableURL = URL(fileURLWithPath: gitPath)
        g.arguments = ["-C", s.repo] + isolatedConfig + ["archive", "--format=tar", commit]
        g.environment = env
        let t = Process()
        t.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        t.arguments = ["-x", "-f", "-", "-C", tree.path]
        t.environment = env
        let pipe = Pipe()
        g.standardInput = FileHandle.nullDevice
        g.standardOutput = pipe
        g.standardError = FileHandle.standardOutput
        t.standardInput = pipe
        t.standardOutput = FileHandle.standardOutput
        t.standardError = FileHandle.standardOutput
        fflush(stdout)
        try t.run()
        do { try g.run() } catch {
            t.terminate()
            t.waitUntilExit()
            throw UpdateError("cannot run git archive: \(error.localizedDescription)")
        }
        // Close this process's ends, so tar sees the end of the archive.
        try? pipe.fileHandleForWriting.close()
        try? pipe.fileHandleForReading.close()
        let wg = watchdog(g, timeout: 600), wt = watchdog(t, timeout: 600)
        g.waitUntilExit()
        t.waitUntilExit()
        wg.cancel(); wt.cancel()
        guard g.terminationStatus == 0, g.terminationReason == .exit else {
            throw UpdateError("git archive \(commit) failed (\(g.terminationStatus))")
        }
        guard t.terminationStatus == 0, t.terminationReason == .exit else {
            throw UpdateError("tar could not unpack the archive (\(t.terminationStatus))")
        }
        log("extracted \(commit) into \(tree.path)")
    }

    /// Runs `<tree>/install.sh --mac --stage <stage> --commit <commit>` in its own process
    /// group. The full commit goes in AgentSignCommit. Returns the staged app.
    /// `inBackground`: nobody waits for it, so it gets what the Mac does not need.
    static func build(tree: URL, stage: URL, commit: String, inBackground: Bool = false) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: stage.path) { try fm.removeItem(at: stage) }
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        let script = tree.appendingPathComponent("install.sh")
        let rv = try? script.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard rv?.isRegularFile == true, rv?.isSymbolicLink != true else { throw UpdateError("the commit has no install.sh") }
        log("building: install.sh --mac --stage \(stage.path) --commit \(commit)")
        fflush(stdout)
        let command = [script.path, "--mac", "--stage", stage.path, "--commit", commit]
        let all = inBackground ? ["/usr/sbin/taskpolicy", "-b"] + command : command
        let time = inBackground ? 4 * buildTimeout : buildTimeout
        let r = spawn(all[0], Array(all.dropFirst()), env: cleanEnv(agent: false), cwd: tree.path, timeout: time, echo: true)
        if r.timedOut { throw UpdateError("the build took more than \(Int(time / 60)) minutes") }
        guard r.status == 0 else {
            throw UpdateError("the build failed (\(r.status)): see the log")
        }
        log("build ok")
        return stage.appendingPathComponent(appName, isDirectory: true)
    }

    /// The staged app is a real folder, is agent-sign.desk, is stamped with `commit`
    /// (AgentSignCommit starts the commit), and has its executable. Returns the executable.
    @discardableResult
    static func checkBundle(_ app: URL, commit: String) throws -> URL {
        let rv = try? app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rv?.isDirectory == true, rv?.isSymbolicLink != true else { throw UpdateError("the build made no \(appName)") }
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw UpdateError("cannot read the new Info.plist") }
        let id = info["CFBundleIdentifier"] as? String ?? ""
        guard id == bundleID else { throw UpdateError("the new app is \(id), not \(bundleID)") }
        let stamped = info["AgentSignCommit"] as? String ?? ""
        guard UpdateLogic.stampMatches(stamped, commit: commit) else {
            throw UpdateError("the new app is stamped \(stamped.isEmpty ? "with no commit" : stamped), not \(commit)")
        }
        let exe = info["CFBundleExecutable"] as? String ?? ""
        guard !exe.isEmpty, !exe.contains("/"), exe != ".", exe != ".." else { throw UpdateError("the new app names no executable") }
        let bin = app.appendingPathComponent("Contents/MacOS/\(exe)")
        let bv = try? bin.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard bv?.isRegularFile == true, bv?.isSymbolicLink != true,
              FileManager.default.isExecutableFile(atPath: bin.path)
        else { throw UpdateError("the new app has no executable \(exe)") }
        log("bundle ok: \(id), \(exe), commit \(stamped)")
        return bin
    }

    /// The tool that checks a code signature. Only a test changes it.
    static var codesign = "/usr/bin/codesign"

    static func checkSignature(_ app: URL, codesign: String = UpdateWorker.codesign) throws {
        let c = run(codesign, ["--verify", "--strict", app.path], env: cleanEnv(agent: false))
        guard c.status == 0 else {
            log("codesign (\(c.status)): \(c.output)")
            throw UpdateError("the new app has no valid code signature")
        }
    }

    /// The SHA-256 of a whole bundle: each path below it with its type, its mode, and its content or link
    /// target. Each field has its length before it, so no two bundles give the same bytes.
    static func bundleHash(_ app: URL) throws -> String {
        var h = SHA256()
        func add(_ d: Data) {
            withUnsafeBytes(of: UInt64(d.count).bigEndian) { h.update(bufferPointer: $0) }
            h.update(data: d)
        }
        func walk(_ url: URL, _ path: String) throws {
            var s = stat()
            guard lstat(url.path, &s) == 0 else { throw UpdateError("cannot read \(path) of the new app: \(String(cString: strerror(errno)))") }
            add(Data(path.utf8))
            add(Data("\(s.st_mode)".utf8))
            switch s.st_mode & S_IFMT {
            case S_IFDIR:
                for n in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() { try walk(url.appendingPathComponent(n), "\(path)/\(n)") }
            case S_IFLNK: add(Data(try FileManager.default.destinationOfSymbolicLink(atPath: url.path).utf8))
            case S_IFREG: add(Data(try FleetSteps.hash(url).utf8))
            default: throw UpdateError("\(path) of the new app is no plain file")
            }
        }
        try walk(app, "")
        return Data(h.finalize()).hex
    }

    static func checkHash(_ app: URL, _ hash: String) throws {
        guard try bundleHash(app) == hash else { throw UpdateError("the new app changed after its build") }
    }

    /// Before the swap: the staged app has a valid code signature, and it starts. A rollback runs
    /// in the new app, so an app that cannot start could not roll back. `list` reads the state
    /// and prints it. The state folder is an empty temporary one, never the owner's.
    static func selfCheck(_ app: URL, commit: String, codesign: String = UpdateWorker.codesign) throws {
        let bin = try checkBundle(app, commit: commit)
        try checkSignature(app, codesign: codesign)
        let state = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-sign-desk-selfcheck-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: state) }
        var env = cleanEnv(agent: false)
        env["AGENT_SIGN_DESK_HOME"] = state.path
        let r = run(bin.path, ["list"], env: env, timeout: 60)
        guard r.status == 0 else {
            log("the new app's list command (\(r.status)): \(r.output)")
            throw UpdateError("the new app does not start: see the log")
        }
        log("self-check ok")
    }

    /// Where a swap keeps the replaced app, next to the installed one.
    static func previousURL(for installed: URL) -> URL {
        installed.deletingLastPathComponent().appendingPathComponent(".agent-sign-desk-previous.app", isDirectory: true)
    }

    /// Puts `new` (staged on the same volume) in place of `installed`, and keeps the replaced
    /// app at `previousURL`. With `keepPrevious`, the app at `previousURL` stays, and the
    /// replaced app stays where the swap put it. On any error, the installed app stays. Returns
    /// where the replaced app is.
    @discardableResult
    static func swap(new: URL, into installed: URL, keepPrevious: Bool = false) throws -> URL {
        let fm = FileManager.default
        guard installed.pathExtension == "app" else { throw UpdateError("\(installed.path) is not an app") }
        let parent = installed.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parent.path), fm.isWritableFile(atPath: installed.path) else {
            throw UpdateError("cannot write \(installed.path)")
        }
        // One atomic step: after it, the new app is at `installed` and the old one at `new`.
        let old: URL
        if renamex_np(new.path, installed.path, UInt32(RENAME_SWAP)) == 0 {
            old = new
        } else {
            let err = errno
            guard err == ENOTSUP else {
                throw UpdateError("cannot swap in the new app: \(String(cString: strerror(err)))")
            }
            // The volume cannot swap: two renames, with a rollback.
            log("the volume cannot swap atomically: two renames")
            old = parent.appendingPathComponent(".agent-sign-desk-old-\(UUID().uuidString).app", isDirectory: true)
            try fm.moveItem(at: installed, to: old)
            do {
                try fm.moveItem(at: new, to: installed)
            } catch {
                do { try fm.moveItem(at: old, to: installed) } catch {
                    log("ROLLBACK FAILED: the old app is at \(old.path)")
                }
                throw UpdateError("cannot move the new app in place: \(error.localizedDescription)")
            }
        }
        log("replaced \(installed.path)")
        if keepPrevious { return old }
        // Keep the old app, so the owner can restore it if the new one does not work.
        let previous = previousURL(for: installed)
        do {
            if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
            try fm.moveItem(at: old, to: previous)
            log("the previous version is at \(previous.path); to restore it, move it to \(installed.path)")
            return previous
        } catch {
            log("the previous version is at \(old.path) (cannot move it to \(previous.path): \(error.localizedDescription))")
            return old
        }
    }

    /// Swaps `installed` and `other` back in one atomic step. Then deletes `other`, which holds
    /// the app that came out. False: the swap failed.
    @discardableResult
    static func swapBack(_ installed: URL, with other: URL) -> Bool {
        guard renamex_np(other.path, installed.path, UInt32(RENAME_SWAP)) == 0 else {
            log("SWAP BACK FAILED: \(String(cString: strerror(errno))). The app at \(other.path) stays")
            return false
        }
        log("swapped \(other.path) back into \(installed.path)")
        do { try FileManager.default.removeItem(at: other) } catch {
            log("cannot delete \(other.path): \(error.localizedDescription)")
        }
        return true
    }

    /// The marker in configDir that names the stage folder and the commit of the staged build.
    static var markerURL: URL { configDir.appendingPathComponent("staged.json") }
    /// The commit that source.json named before the last swap. A rollback restores it.
    static var previousCommitURL: URL { configDir.appendingPathComponent("previous-commit") }
    /// "<count> <unix time> [clean]": the quick launches of the updated app, the time of the last
    /// one, and "clean" when it ended with a clean exit.
    static var launchCountURL: URL { configDir.appendingPathComponent("launch-count") }
    /// The commit that a rollback removed. A check does not install it again.
    static var failedCommitURL: URL { configDir.appendingPathComponent("failed-commit") }

    /// The commit whose allowed_signers an install still has to pin. A stop between the swap and
    /// the pin leaves it, and so does a pin that failed. The next start tries the pin again.
    static var pendingPinURL: URL { configDir.appendingPathComponent("pin-pending") }

    /// The commit in failed-commit, when it is a full commit ID.
    static func failedCommit() -> String? { readCommit(failedCommitURL) }

    /// The full commit ID in a file of configDir, or nil.
    static func readCommit(_ url: URL) -> String? {
        let text = (try? String(contentsOf: url, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let text, UpdateLogic.isCommit(text) else { return nil }
        return text
    }

    static func clearFailedCommit() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: failedCommitURL.path) else { return }
        do {
            try fm.removeItem(at: failedCommitURL)
            log("deleted \(failedCommitURL.path)")
        } catch {
            log("cannot delete \(failedCommitURL.path): \(error.localizedDescription)")
        }
    }

    struct Staged: Codable {
        var dir: String
        var commit: String
        /// `bundleHash` of the app, from right after its build. A file without it is from an older desk.
        var hash: String
    }

    /// A new stage folder name next to the installed app, unique to this attempt.
    static func newStage(next installed: URL) -> URL {
        installed.deletingLastPathComponent()
            .appendingPathComponent(UpdateLogic.stagePrefix + UUID().uuidString, isDirectory: true)
    }

    /// True for a stage folder of this updater: next to the installed app, with the stage prefix.
    static func isStage(_ dir: URL, next installed: URL) -> Bool {
        let name = dir.lastPathComponent
        return name.hasPrefix(UpdateLogic.stagePrefix) && name.count > UpdateLogic.stagePrefix.count
            && !name.contains("/") && dir.deletingLastPathComponent().standardizedFileURL.path
            == installed.deletingLastPathComponent().standardizedFileURL.path
    }

    /// The marker, when it names a stage folder next to the installed app.
    static func readMarker(next installed: URL) -> (dir: URL, commit: String, hash: String)? {
        guard let data = try? Data(contentsOf: markerURL),
              let m = try? JSONDecoder().decode(Staged.self, from: data), UpdateLogic.isCommit(m.commit)
        else { return nil }
        let dir = URL(fileURLWithPath: m.dir, isDirectory: true)
        guard isStage(dir, next: installed) else { return nil }
        return (dir, m.commit, m.hash)
    }

    static func writeMarker(stage: URL, commit: String, hash: String) throws {
        let data = try JSONEncoder().encode(Staged(dir: stage.path, commit: commit, hash: hash))
        try data.write(to: markerURL, options: .atomic)
    }

    static func removeMarker() {
        let fm = FileManager.default
        if fm.fileExists(atPath: markerURL.path) { try? fm.removeItem(at: markerURL) }
    }

    /// The staged build of `commit`, when the marker names it, it is still the app of that build, and its
    /// code signature is good. Else it deletes the staged build that the marker names, and the marker.
    static func stagedBuild(next installed: URL, commit: String) -> (stage: URL, app: URL, hash: String)? {
        guard let m = readMarker(next: installed) else {
            removeMarker()
            return nil
        }
        let app = m.dir.appendingPathComponent(appName, isDirectory: true)
        if m.commit == commit {
            do {
                try checkBundle(app, commit: commit)
                try checkHash(app, m.hash)
                try checkSignature(app)
                return (m.dir, app, m.hash)
            } catch {
                log("the staged build of \(commit) is not usable: \(UpdateError.text(error))")
            }
        }
        removeMarker()
        try? FileManager.default.removeItem(at: m.dir)
        return nil
    }

    /// Deletes the staged build that the marker names: there is nothing to install.
    static func dropStaged(next installed: URL) {
        if let m = readMarker(next: installed) {
            log("deleted the prepared version \(UpdateLogic.short(m.commit)): it is not needed")
            try? FileManager.default.removeItem(at: m.dir)
        }
        removeMarker()
    }

    /// Builds `commit` for a later install: the checks and the steps of an install, without the swap. A
    /// good build that is there already stays. The marker comes last, so a build that stopped in the
    /// middle is never used.
    static func prepare(_ s: UpdateLogic.Source, stamped: String?, commit: String, next installed: URL) throws {
        _ = try trusted(s, stamped: stamped, commit: commit)
        if stagedBuild(next: installed, commit: commit) != nil { return }
        let fm = FileManager.default, stage = newStage(next: installed)
        let work = fm.temporaryDirectory.appendingPathComponent("agent-sign-desk-prepare-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let tree = work.appendingPathComponent("tree", isDirectory: true)
            try extract(s, commit: commit, into: tree)
            let app = try build(tree: tree, stage: stage, commit: commit, inBackground: true)
            // The hash first: the self-check starts the app.
            let hash = try bundleHash(app)
            try selfCheck(app, commit: commit)
            try checkHash(app, hash)
            try writeMarker(stage: stage, commit: commit, hash: hash)
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
        log("prepared \(commit) in \(stage.path)")
    }

    /// The charge, when this Mac runs on its battery.
    static func battery() -> Int? { FleetPlan.battery(run("/usr/bin/pmset", ["-g", "batt"]).output) }

    /// At start: deletes the stage folders next to the app, except the one that the marker names.
    static func cleanStages(next installed: URL) {
        let fm = FileManager.default
        let parent = installed.deletingLastPathComponent()
        let keep = readMarker(next: installed)?.dir.lastPathComponent
        if keep == nil { removeMarker() }
        guard let names = try? fm.contentsOfDirectory(atPath: parent.path) else { return }
        for n in names where n.hasPrefix(UpdateLogic.stagePrefix) && n != keep {
            let dir = parent.appendingPathComponent(n, isDirectory: true)
            do {
                try fm.removeItem(at: dir)
                log("deleted the stale stage \(dir.path)")
            } catch {
                log("cannot delete \(dir.path): \(error.localizedDescription)")
            }
        }
    }

    /// After the swap: source.json gets the new commit. It throws when it cannot write the file.
    static func writeSource(_ s: UpdateLogic.Source, commit: String) throws {
        var n = s
        n.commit = commit
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            try enc.encode(n).write(to: sourceURL, options: .atomic)
        } catch {
            throw UpdateError("cannot write \(sourceURL.path): \(error.localizedDescription)")
        }
        log("source.json: commit \(commit)")
    }

    /// Swaps the staged `app` in, and writes `commit` to source.json. When source.json cannot
    /// take it, it swaps back. `proven`: the running version reached a relay. An unproven version
    /// does not replace the previous app that an earlier update kept: that one is the last known
    /// good app, and a rollback must bring it back.
    ///
    /// `hash`: of the app right after its build. The app can have waited for hours, so it counts now. Only a
    /// test leaves it out.
    static func replace(_ installed: URL, with app: URL, base: UpdateLogic.Source, commit: String, proven: Bool, hash: String? = nil) throws {
        let fm = FileManager.default
        try checkBundle(app, commit: commit)
        if let hash { try checkHash(app, hash) }
        // Without previous-commit, the previous app is only a leftover: a good poll deletes that
        // file first, then the app.
        let keep = !proven && fm.fileExists(atPath: previousURL(for: installed).path)
            && readCommit(previousCommitURL) != nil
        // The marker goes first: a stage that is swapped is never used again.
        removeMarker()
        // A pin that failed for an earlier install stays pending when this one does not go through.
        let pending = try? Data(contentsOf: pendingPinURL)
        do { try Data((commit + "\n").utf8).write(to: pendingPinURL, options: .atomic) } catch {
            throw UpdateError("cannot write \(pendingPinURL.path): \(error.localizedDescription)")
        }
        do {
            // The swap first. When source.json cannot take the new commit, swap back.
            let old = try swap(new: app, into: installed, keepPrevious: keep)
            do {
                try writeSource(base, commit: commit)
            } catch {
                swapBack(installed, with: old)
                throw error
            }
            guard keep else { return notePrevious(commit: base.commit) }
            log("the replaced version never reached a relay: the version before it stays for a rollback")
            try? fm.removeItem(at: launchCountURL)
            do { try fm.removeItem(at: old) } catch {
                log("cannot delete \(old.path): \(error.localizedDescription)")
            }
        } catch {
            if let pending {
                try? pending.write(to: pendingPinURL, options: .atomic)
            } else {
                try? fm.removeItem(at: pendingPinURL)
            }
            throw error
        }
    }

    /// After the swap: keeps the commit of the replaced app for a rollback, and starts the
    /// launch count again.
    static func notePrevious(commit: String) {
        do {
            try Data((commit + "\n").utf8).write(to: previousCommitURL, options: .atomic)
        } catch {
            log("cannot write \(previousCommitURL.path): \(error.localizedDescription)")
        }
        try? FileManager.default.removeItem(at: launchCountURL)
    }

    /// The new version works: the launch count and the previous commit go.
    static func clearRollback() {
        let fm = FileManager.default
        for u in [launchCountURL, previousCommitURL] where fm.fileExists(atPath: u.path) { try? fm.removeItem(at: u) }
    }

    /// At a clean exit (Quit, a logout, SIGTERM): the next launch is not a sign of a crash. Only
    /// a launch that noteLaunch counted has a record. A second call changes nothing.
    static func noteCleanExit() {
        guard let text = try? String(contentsOf: launchCountURL, encoding: .utf8) else { return }
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard parts.count == 2 else { return }
        try? Data("\(parts[0]) \(parts[1]) clean\n".utf8).write(to: launchCountURL, options: .atomic)
    }

    /// At start, before the first poll. When an update kept the previous app, it counts this
    /// launch. A launch less than `quickLaunch` after the one before adds 1, unless the one before
    /// ended with a clean exit. Any other launch starts the count at 1. A good poll deletes the
    /// count. So each counted launch shows that the launch before it crashed before it reached a
    /// relay. When the count passes
    /// `crashLoopLaunches`, 3 launches crashed: it swaps the previous app back, keeps the failed
    /// commit in failed-commit, and restores the previous commit in source.json. True: it rolled
    /// back, and the desk must restart.
    static func noteLaunch(installed: URL) -> Bool {
        let fm = FileManager.default
        guard installed.pathExtension == "app" else { return false }
        let previous = previousURL(for: installed)
        guard fm.fileExists(atPath: previous.path) else {
            clearRollback()
            return false
        }
        let now = Date().timeIntervalSince1970
        let text = (try? String(contentsOf: launchCountURL, encoding: .utf8)) ?? ""
        let count = UpdateLogic.launchCount(record: text, now: now)
        guard count > UpdateLogic.crashLoopLaunches else {
            do {
                try Data("\(count) \(Int(now))\n".utf8).write(to: launchCountURL, options: .atomic)
            } catch {
                log("cannot write \(launchCountURL.path): \(error.localizedDescription)")
            }
            log("quick launch \(count) of the updated app before it reaches a relay")
            return false
        }
        log("the updated app crashed \(count - 1) times before it reached a relay: rolling back to \(previous.path)")
        let prior = readCommit(previousCommitURL)
        guard swapBack(installed, with: previous) else { return false }
        clearRollback()
        if let data = try? Data(contentsOf: sourceURL), let s = UpdateLogic.parseSource(data) {
            do {
                try Data((s.commit + "\n").utf8).write(to: failedCommitURL, options: .atomic)
                log("failed-commit: \(s.commit). Checks skip it")
            } catch {
                log("cannot write \(failedCommitURL.path): \(error.localizedDescription)")
            }
            if let prior {
                do { try writeSource(s, commit: prior) } catch { log(UpdateError.text(error)) }
            } else {
                log("no valid previous commit: source.json stays")
            }
        } else {
            log("no valid source.json: source.json stays, and no failed-commit")
        }
        return true
    }

    /// The allowed_signers of `commit`, as the pinned file holds it. nil: no such plain file. It
    /// throws when git fails.
    static func signers(_ s: UpdateLogic.Source, commit: String) throws -> Data? {
        guard var content = try file(s, commit: commit, path: "allowed_signers") else { return nil }
        if content.last != UInt8(ascii: "\n") { content.append(UInt8(ascii: "\n")) }
        return content
    }

    /// Set when the pinned signers are not the allowed_signers of the installed commit. For
    /// example, a key that the commit removes signed the commit itself, so the old file stays. A
    /// pinned file that does not verify the installed commit needs --repin, as install.sh says.
    static func signersNote(_ s: UpdateLogic.Source) -> String? {
        guard let content = try? signers(s, commit: s.commit), content != (try? Data(contentsOf: signersURL)) else { return nil }
        let note = "The trusted signing keys are not the ones in this version's allowed_signers"
        let v = verifySignature(s, commit: s.commit, signers: signersURL)
        if v.failed { return note }
        return note + (v.ok ? ". Sign the next release with a key that is in both files"
            : ", and they do not verify this version. If you trust it, run ./install.sh --mac --repin")
    }

    /// After the swap, and at start when an install left its pin pending: pins the signers of the
    /// commit. Only for the commit of that install: a rollback must not bring an older signers file
    /// back. A pin that failed stays pending.
    static func finishPin(_ s: UpdateLogic.Source) {
        if let c = readCommit(pendingPinURL), c == s.commit, pinSigners(s, commit: c) == .failed {
            log("the pin of \(c) stays pending: the next start tries it again")
            return
        }
        try? FileManager.default.removeItem(at: pendingPinURL)
    }

    /// Set when the LaunchAgent on this Mac is not the one of the installed commit. The desk runs
    /// as that LaunchAgent, so it cannot load a new one itself. A Mac with no LaunchAgent has no note.
    static func agentNote(_ s: UpdateLogic.Source) -> String? {
        func dict(_ d: Data) -> NSDictionary? {
            (try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any])
                .map { NSDictionary(dictionary: $0) }
        }
        let installed = home.appendingPathComponent("Library/LaunchAgents/\(bundleID).plist")
        guard let now = try? Data(contentsOf: installed),
              let template = try? file(s, commit: s.commit, path: "app/desk/\(bundleID).plist") else { return nil }
        // As app/desk/install.sh fills it in.
        let filled = String(decoding: template, as: UTF8.self).replacingOccurrences(of: "HOME_DIR", with: home.path)
        guard let want = dict(Data(filled.utf8)), dict(now) != want else { return nil }
        return "This version has a new LaunchAgent. Run ./install.sh --mac to finish the update"
    }

    enum PinResult {
        case pinned
        /// The commit's allowed_signers is not to be pinned: a new try gives the same answer.
        case refused
        /// Git or a file operation failed: a new try can work.
        case failed
    }

    /// After the swap: the pinned signers become the commit's allowed_signers, but only when the
    /// pinned file verifies the commit, and the new file verifies it too. Else the old file stays.
    @discardableResult
    static func pinSigners(_ s: UpdateLogic.Source, commit: String) -> PinResult {
        let content: Data
        do {
            guard let c = try signers(s, commit: commit) else {
                log("no plain allowed_signers in \(commit): the pinned file stays")
                return .refused
            }
            content = c
        } catch {
            log("\(UpdateError.text(error)): the pinned file stays")
            return .failed
        }
        let old = verifySignature(s, commit: commit, signers: signersURL)
        guard old.ok else {
            log("the pinned allowed_signers does not verify \(commit) \(old.output): the pinned file stays")
            return old.failed ? .failed : .refused
        }
        let fm = FileManager.default
        let temp = configDir.appendingPathComponent("allowed_signers.new-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temp) }
        guard fm.createFile(atPath: temp.path, contents: content,
                            attributes: [.posixPermissions: 0o600]) else {
            log("cannot write \(temp.path): the pinned file stays")
            return .failed
        }
        let v = verifySignature(s, commit: commit, signers: temp)
        guard v.ok else {
            log("the new allowed_signers does not verify \(commit) \(v.output): the pinned file stays")
            return v.failed ? .failed : .refused
        }
        guard rename(temp.path, signersURL.path) == 0 else {
            log("cannot replace \(signersURL.path): \(String(cString: strerror(errno)))")
            return .failed
        }
        log("pinned the allowed_signers of \(commit)")
        return .pinned
    }
}

/// Updates Agent Sign Desk from its source: fetches the branch, checks the newest commit, builds a
/// clean extract, and swaps the app. Off by default. Use it on the main thread only. Git, the
/// build, and the files run off the main thread.
@MainActor
final class Updater: ObservableObject {
    static let checkInterval: TimeInterval = 6 * 3600

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        /// The newest commit is trusted, but its subject does not mark a release.
        case notRelease(String)
        case available(String)
        /// Built, but an approval card was open. It tries again later.
        case waiting(String)
        case installing(String)
        /// A check refused the newest commit.
        case refused(String)
        case failed(String)
    }

    enum Outcome { case installed, deferred, failed }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastChecked: Date?
    @Published private(set) var source: UpdateLogic.Source?
    /// nil: updates can work. Else why they cannot.
    @Published private(set) var unavailableReason: String?
    /// The newest release that a check trusted. The other parts get it too.
    @Published private(set) var target: FleetPlan.Target?
    /// The commit whose app is built and waits for the owner's click. And: a build for that runs.
    @Published private(set) var prepared: String?
    @Published private(set) var isPreparing = false
    private var preparation: Task<Void, Never>?
    private var prepareFailures = 0
    private var nextPrepare = Date.distantPast
    /// For tests: the battery, what happens in place of a restart, and the settings.
    var battery: @Sendable () -> Int? = { UpdateWorker.battery() }
    var restartApp: ((URL) -> Void)?
    var checksByItself: () -> Bool = { DeskSettings.checks() }
    /// "Install and restart": the update of every part, the relays first. nil: only this app.
    var updateAll: (() -> Void)?
    /// A check of this process ended, and the last one that ended did not refuse the branch. An older
    /// target can be from a key that the owner has revoked since then.
    @Published private(set) var checked = false
    /// Why the last check gave no answer, or refused the newest commit.
    @Published private(set) var checkProblem: String?
    /// The same as a reason, for the screens. A missing setup comes first.
    var trouble: FleetPlan.Trouble? {
        guard canUpdate else { return source != nil && installed.pathExtension == "app" ? .noSigners : .unavailable }
        return checkTrouble
    }
    @Published private var checkTrouble: FleetPlan.Trouble?
    /// Called before each restart into another version.
    var willRestart: (() -> Void)?
    /// Set when the installed app's commit is not the one in source.json.
    @Published private(set) var mismatchNote: String?
    /// Set when the pinned signers are not the ones of the installed commit.
    @Published private(set) var signersNote: String?
    /// Set when the installed commit needs a LaunchAgent that is not on this Mac.
    @Published private(set) var agentNote: String?
    /// The available commit that a rollback removed before. Only a check that the owner started
    /// offers it again.
    @Published private(set) var crashedBefore: String?
    /// The commit this process put in place. Set: the swap is done and a restart is pending.
    @Published private(set) var installedCommit: String?
    /// CFBundleShortVersionString, or empty.
    let current: String
    /// The commit of the running app: AgentSignCommit in its Info.plist (bundle.sh writes it), else
    /// the commit in source.json at start.
    let runningCommit: String?
    /// AgentSignCommit of the running app, when it is a valid stamp. It is the base for checks.
    let stamped: String?
    /// The next automatic check.
    @Published private(set) var nextAuto = Date().addingTimeInterval(60)
    private var loop: Task<Void, Never>?
    /// Automatic checks in a row that failed.
    private var autoFailures = 0
    private var sawGoodPoll = false
    /// The start-up work on old stage folders and on an install that stopped early. An install
    /// waits for it.
    private var cleanup: Task<Void, Never>?
    private var termSource: DispatchSourceSignal?
    /// The app that an update replaces. A test gives another one.
    private let installed: URL

    init(installed: URL = Bundle.main.bundleURL) {
        self.installed = installed
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        current = v.trimmingCharacters(in: .whitespacesAndNewlines)
        let stamped = (Bundle.main.infoDictionary?["AgentSignCommit"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if UpdateLogic.isStamp(stamped) {
            self.stamped = stamped
            runningCommit = stamped
        } else {
            self.stamped = nil
            runningCommit = UpdateWorker.loadSource().source?.commit
        }
        reload()
        if installed.pathExtension == "app" {
            cleanup = Task.detached { UpdateWorker.cleanStages(next: installed) }
        }
    }

    var canUpdate: Bool { unavailableReason == nil }

    var busy: Bool {
        switch phase {
        case .checking, .installing: return true
        default: return false
        }
    }

    /// The commit that "Install and restart" installs.
    var available: String? {
        if installedCommit != nil { return nil }
        switch phase {
        case .available(let c), .waiting(let c): return c
        default: return nil
        }
    }

    /// For Settings, for example: "Commit abc1234. Up to date. Checked 10:42."
    var summary: String {
        var s = UpdateLogic.label(version: current, commit: runningCommit) + "."
        if let why = unavailableReason { return s + " " + why }
        if installedCommit == nil {
            for note in [mismatchNote, agentNote, signersNote] { if let note { s += " \(note)." } }
        }
        if let c = installedCommit {
            return s + " Commit \(UpdateLogic.short(c)) is installed. Restart pending: quit and open Agent Sign Desk to finish."
        }
        switch phase {
        case .idle: if lastChecked == nil { s += " Not checked yet." }
        case .checking: s += " Checking for updates."
        case .upToDate: s += " Up to date."
        case .notRelease(let c): s += " The newest commit \(UpdateLogic.short(c)) is not a release."
        case .available(let c):
            s += " Commit \(UpdateLogic.short(c)) is available."
            if c == crashedBefore { s += " Warning: it crashed at launch before, and the desk rolled it back." }
        case .waiting(let c): s += " Commit \(UpdateLogic.short(c)) installs when the approval card closes and no key change runs."
        case .installing(let step): s += " Installing: \(step)."
        case .refused(let e): s += " \(e)."
        case .failed(let e): s += " Update failed: \(e)."
        }
        if let d = lastChecked { s += " Checked \(DeskState.timeFormat.string(from: d))." }
        return s
    }

    private func log(_ s: String) { UpdateWorker.log(s) }

    /// Reads source.json and the pinned signers again.
    private func reload() {
        let (s, why) = UpdateWorker.loadSource()
        let reason = installed.pathExtension != "app" ? "Updates need the installed app." : why
        // Publish only a change: tick() reloads every 30 s.
        if source != s { source = s }
        if unavailableReason != reason { unavailableReason = reason }
        // After a swap, this process runs the old app: no mismatch then.
        var m: String?
        if installedCommit == nil, let st = stamped, let s, !s.commit.hasPrefix(st) {
            m = "Installed app and source.json disagree"
        }
        if mismatchNote != m {
            if let m, let s { log("\(m): the app is \(stamped ?? "?"), source.json names \(s.commit)") }
            mismatchNote = m
        }
    }

    /// Starts the timer: the first automatic check 60 s after start, then every 6 h.
    func start() {
        guard loop == nil else { return }
        let auto = DeskSettings.installs() ? "on" : "off"
        log(unavailableReason ?? "commit \(runningCommit ?? "?"), automatic updates \(auto)")
        watchForExit()
        finishInstall()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self else { return }
                await self.tick()
            }
        }
    }

    /// Records a clean exit: Quit and a logout (AppKit posts the notification), and SIGTERM from
    /// launchd, which AppKit does not see.
    private func watchForExit() {
        // NSApplication.willTerminateNotification. The app never removes this observer.
        _ = NotificationCenter.default.addObserver(forName: Notification.Name("NSApplicationWillTerminateNotification"),
                                                   object: nil, queue: nil) { _ in UpdateWorker.noteCleanExit() }
        // An empty handler, not SIG_IGN: a child process would inherit SIG_IGN.
        signal(SIGTERM) { _ in }
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        source.setEventHandler {
            UpdateWorker.noteCleanExit()
            // Then end as before: by the signal.
            signal(SIGTERM, SIG_DFL)
            kill(getpid(), SIGTERM)
        }
        source.resume()
        termSource = source
    }

    /// At start: finishes the pin of an install that stopped early, and sets the notes on what the
    /// update did not change.
    private func finishInstall() {
        guard canUpdate, installedCommit == nil, let src = source else { return }
        let mark = stamped, before = cleanup
        cleanup = Task { [weak self] in
            await before?.value
            let notes = await Task.detached { () -> (signers: String?, agent: String?) in
                guard let s = try? UpdateWorker.base(src, stamped: mark) else { return (nil, nil) }
                UpdateWorker.finishPin(s)
                return (UpdateWorker.signersNote(s), UpdateWorker.agentNote(s))
            }.value
            for n in [notes.signers, notes.agent] { if let n { UpdateWorker.log(n) } }
            self?.signersNote = notes.signers
            self?.agentNote = notes.agent
        }
    }

    #if DEBUG
    /// For tests: the next automatic check is due.
    func checkNowForTests() { nextAuto = .distantPast }
    #endif

    /// Each 30 s. With the checks off, it contacts nothing.
    func tick() async {
        // install.sh can write source.json and the pinned signers after this process started.
        if !busy { reload() }
        defer { startPreparation() }
        guard canUpdate, installedCommit == nil, !busy, checksByItself(), Date() >= nextAuto else { return }
        // With automatic updates off, too: the desk says what is behind. `FleetState` installs.
        nextAuto = Date().addingTimeInterval(Self.checkInterval)
        await check(automatic: true)
        if case .failed = phase {
            autoFailures += 1
            nextAuto = Date().addingTimeInterval(UpdateLogic.retryDelay(failures: autoFailures))
        }
    }

    /// Fetches the branch, and checks its newest commit. Returns it when it can be installed. An
    /// automatic check skips a commit that a rollback removed. The owner's check offers it again,
    /// with a warning.
    @discardableResult
    func check(automatic: Bool = false) async -> String? {
        guard !busy else { return nil }
        reload()
        guard canUpdate, let src = source else { return nil }
        let pending = installedCommit
        let mark = self.stamped
        phase = .checking
        log("checking \(src.repo) origin/\(src.branch)")
        do {
            let (found, failed, standing) = try await Task.detached {
                let base = try UpdateWorker.base(src, stamped: mark)
                let found = try UpdateWorker.check(base, pending: pending)
                return (found, UpdateWorker.failedCommit(), UpdateWorker.standing(src, .desk, commit: base.commit, target: found.newest))
            }.value
            lastChecked = Date()
            autoFailures = 0
            (checkProblem, checkTrouble) = (nil, nil)
            checked = true
            if let t = found.target, t != target { target = t }
            crashedBefore = found.newest == failed ? failed : nil
            // A rollback removed this commit: do not install it again by itself.
            if automatic, found.candidate, found.newest == failed {
                log("commit \(found.newest) crashed at launch and rolled back: skipped")
                phase = .refused("Skipped \(UpdateLogic.short(found.newest)): it crashed at launch")
                return nil
            }
            // The release changes only other parts: there is nothing to install here.
            if !(found.candidate && standing != .current), preparation == nil {
                prepared = nil
                let installed = installed
                await Task.detached { UpdateWorker.dropStaged(next: installed) }.value
            }
            if found.candidate, standing != .current {
                log("commit \(found.newest) is available")
                phase = .available(found.newest)
                return found.newest
            }
            if found.unreleased {
                log("commit \(found.newest) is not a release: its subject does not start with \"\(UpdateLogic.releasePrefix)\"")
                phase = .notRelease(found.newest)
                return nil
            }
            log("up to date (\(runningCommit ?? src.commit))")
            phase = .upToDate
        } catch {
            lastChecked = Date()
            log("check failed: \(UpdateError.text(error))")
            let refused = (error as? UpdateError)?.refused == true
            phase = refused ? .refused(UpdateError.text(error)) : .failed(UpdateError.text(error))
            if refused { checked = false }
            checkTrouble = (error as? UpdateError)?.rewritten == true ? .rewritten : refused ? .refused : .checkFailed
            checkProblem = refused ? UpdateError.text(error) : "The last check for a release failed. The log has the reason"
        }
        return nil
    }

    // MARK: The prepared version

    /// Starts to prepare the version that the last check offered, when this is a good moment.
    private func startPreparation() {
        guard preparation == nil, case .available(let commit) = phase, commit != prepared, Date() >= nextPrepare else { return }
        Task { await prepare() }
    }

    /// Builds the version that the last check offered. The click then only replaces the app.
    func prepare() async {
        if let preparation { return await preparation.value }
        guard canUpdate, checked, installedCommit == nil, let src = source, case .available(let commit) = phase, commit == target?.commit, commit != prepared,
              // It crashed here before. Only the owner's click tries it again.
              commit != crashedBefore else { return }
        // A request comes first.
        guard PollGate.shared.isIdle else { return }
        let mark = stamped, installed = installed, battery = battery, before = cleanup
        let work = Task { @MainActor in
            await before?.value
            if let charge = await Task.detached(operation: { battery() }).value, charge <= FleetPlan.minBattery { return }
            isPreparing = true
            // Another version that waited is not the newest one any more.
            prepared = nil
            let failure = await Task.detached { () -> Error? in
                do { try UpdateWorker.prepare(src, stamped: mark, commit: commit, next: installed) } catch { return error }
                return nil
            }.value
            isPreparing = false
            if let failure {
                prepareFailures += 1
                nextPrepare = Date().addingTimeInterval(UpdateLogic.retryDelay(failures: prepareFailures))
                log("cannot prepare \(UpdateLogic.short(commit)): \(UpdateError.text(failure))")
            } else {
                prepareFailures = 0
                prepared = commit
            }
        }
        preparation = work
        await work.value
        preparation = nil
    }

    /// The owner's "Install and restart".
    func install(_ commit: String) async {
        if let updateAll { updateAll() } else { await installDesk(commit) }
    }

    /// Checks the commit again, builds it from a clean extract, swaps, and restarts. Any failure
    /// leaves the installed app as it was. `began`: a step starts.
    @discardableResult
    func installDesk(_ commit: String, began: (FleetPlan.Reason) -> Void = { _ in }) async -> Outcome {
        guard !busy else { return .failed }
        guard installedCommit == nil else {
            log("commit \(installedCommit ?? "?") is installed and waits for a restart: no new install")
            return .failed
        }
        reload()
        guard canUpdate, let src = source else { return .failed }
        let installed = self.installed
        let mark = self.stamped
        // Busy before the first await, so a second click does not start a second install.
        phase = .installing("preparing")
        await cleanup?.value
        // The build that runs can be this one.
        if let preparation {
            began(.building)
            await preparation.value
        }
        prepared = nil
        var stage = UpdateWorker.newStage(next: installed)
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-sign-desk-update-\(UUID().uuidString)", isDirectory: true)
        let tree = work.appendingPathComponent("tree", isDirectory: true)
        let short = UpdateLogic.short(commit)
        // The extract can be large: delete it off the main thread.
        defer { Task.detached { try? FileManager.default.removeItem(at: work) } }
        do {
            log("installing \(commit) into \(installed.path)")
            phase = .installing("checking commit \(short)")
            let base = try await Task.detached { try UpdateWorker.trusted(src, stamped: mark, commit: commit) }.value
            let app: URL, hash: String
            if let staged = await Task.detached(operation: { UpdateWorker.stagedBuild(next: installed, commit: commit) }).value {
                // An earlier attempt built this commit, then waited for an approval card.
                log("using the staged build of \(commit) in \(staged.stage.path)")
                (stage, app, hash) = staged
            } else {
                phase = .installing("extracting commit \(short)")
                began(.unpacking)
                try await Task.detached {
                    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
                    try UpdateWorker.extract(src, commit: commit, into: tree)
                }.value
                phase = .installing("building commit \(short), this takes minutes")
                began(.building)
                let target = stage
                (app, hash) = try await Task.detached { () throws -> (URL, String) in
                    let app = try UpdateWorker.build(tree: tree, stage: target, commit: commit)
                    try UpdateWorker.checkBundle(app, commit: commit)
                    let hash = try UpdateWorker.bundleHash(app)
                    try UpdateWorker.writeMarker(stage: target, commit: commit, hash: hash)
                    return (app, hash)
                }.value
            }
            phase = .installing("testing the new app")
            try await Task.detached { try UpdateWorker.selfCheck(app, commit: commit) }.value
            phase = .installing("waiting for the approval card to close")
            guard await holdGate() else {
                // Keep the build: the next attempt uses it, at the retry interval.
                log("deferred: an approval card is open, or a key change runs")
                phase = .waiting(commit)
                return .deferred
            }
            phase = .installing("replacing the app")
            began(.installing)
            do {
                let proven = sawGoodPoll
                try await Task.detached {
                    try UpdateWorker.replace(installed, with: app, base: base, commit: commit, proven: proven, hash: hash)
                }.value
            } catch {
                PollGate.shared.release()
                throw error
            }
            installedCommit = commit
            mismatchNote = nil
            let used = stage
            await Task.detached {
                var now = base
                now.commit = commit
                UpdateWorker.finishPin(now)
                // Empty now, unless the old app could not move to the previous-version path.
                if (try? FileManager.default.contentsOfDirectory(atPath: used.path))?.isEmpty == true {
                    try? FileManager.default.removeItem(at: used)
                }
            }.value
            phase = .installing("restarting")
            restart(installed)
            return .installed
        } catch {
            let failed = stage
            Task.detached {
                if UpdateWorker.readMarker(next: installed)?.dir.lastPathComponent == failed.lastPathComponent {
                    UpdateWorker.removeMarker()
                }
                try? FileManager.default.removeItem(at: failed)
            }
            log("install failed: \(UpdateError.text(error))")
            let refused = (error as? UpdateError)?.refused == true
            phase = refused ? .refused(UpdateError.text(error)) : .failed(UpdateError.text(error))
            return .failed
        }
    }

    /// After each poll. At the first poll that reaches a relay, this version works: delete the
    /// previous version that an update kept. When an update installed this version, the failed
    /// commit goes too: it is an older one, or it works now.
    func notePoll(reachable: [String: Bool]) {
        guard !sawGoodPoll, installedCommit == nil, reachable.values.contains(true) else { return }
        sawGoodPoll = true
        guard installed.pathExtension == "app" else { return }
        let previous = UpdateWorker.previousURL(for: installed)
        Task.detached {
            // Without previous-commit, the previous app is a leftover, for example of a rollback.
            let updated = UpdateWorker.readCommit(UpdateWorker.previousCommitURL) != nil
            UpdateWorker.clearRollback()
            guard FileManager.default.fileExists(atPath: previous.path) else { return }
            if updated { UpdateWorker.clearFailedCommit() }
            do {
                try FileManager.default.removeItem(at: previous)
                UpdateWorker.log("this version works: deleted \(previous.path)")
            } catch {
                UpdateWorker.log("cannot delete \(previous.path): \(error.localizedDescription)")
            }
        }
    }

    /// Waits up to 30 s until no request and no key change is in progress, then holds the gate.
    private func holdGate() async -> Bool {
        for _ in 0..<60 {
            if PollGate.shared.tryHold() { return true }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return false
    }

    /// The pid that `launchctl print` shows for the job, from its "pid = N" line. nil: none.
    private static func launchdPID(_ output: String) -> pid_t? {
        for line in output.split(whereSeparator: \.isNewline) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("pid = "), let n = pid_t(t.dropFirst("pid = ".count)) { return n }
        }
        return nil
    }

    /// After a rollback at start: the gate is held, and the desk restarts with the app
    /// that is back in place.
    func restartAfterRollback() {
        installedCommit = source?.commit ?? "previous"
        phase = .installing("restarting")
        restart(installed)
    }

    /// The owner's "Restart": the new app is in place, and the restart after its install did not work.
    func restartNow() async {
        guard installedCommit != nil, !busy else { return }
        let before = phase
        phase = .installing("restarting")
        guard await holdGate() else {
            phase = before
            return
        }
        restart(installed)
    }

    /// When launchd runs this copy: it restarts the LaunchAgent with the new app. When the job is
    /// loaded but this is another copy: start the job, then quit. Without the LaunchAgent: open
    /// the new app after this copy quits.
    private func restart(_ app: URL) {
        willRestart?()
        if let restartApp { return restartApp(app) }
        let target = "gui/\(getuid())/\(UpdateWorker.bundleID)"
        let printed = UpdateWorker.run("/bin/launchctl", ["print", target])
        let loaded = printed.status == 0
        if loaded, Self.launchdPID(printed.output) == getpid() {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            p.arguments = ["kickstart", "-k", target]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                log("restarting: launchctl kickstart -k \(target)")
            } catch {
                log("launchctl kickstart failed: \(error.localizedDescription)")
            }
            // launchd stops this copy. If it is still here later, keep the desk working.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                PollGate.shared.release()
                self?.log("the restart did not happen: the new version starts at the next launch")
                self?.phase = .failed("Restart did not happen. Quit and open Agent Sign Desk to finish")
            }
            return
        }
        if loaded {
            let k = UpdateWorker.run("/bin/launchctl", ["kickstart", target])
            if k.status == 0 {
                log("restarting: launchctl kickstart \(target), then quit this copy")
                NSApp.terminate(nil)
                return
            }
            log("launchctl kickstart failed (\(k.status)): \(k.output); opening the app instead")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        // Wait until this copy is gone, so the new one takes the lock, then open the app.
        p.arguments = ["-c", "while kill -0 \"$2\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$1\"",
                       "sh", app.path, String(getpid())]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            log("restarting: open \(app.path) after quit")
            NSApp.terminate(nil)
        } catch {
            PollGate.shared.release()
            log("cannot start the new app: \(error.localizedDescription)")
            phase = .failed("Installed. Quit and open Agent Sign Desk to finish")
        }
    }
}
#endif
