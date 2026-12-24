#if os(macOS)
import AgentSignCore
import AppKit
import Foundation

/// The files that the desk and the command line share.
enum FleetFiles {
    static func rollout(_ dir: URL) -> URL { dir.appendingPathComponent("rollout.json") }
    private static func requests(_ dir: URL) -> URL { dir.appendingPathComponent("update-requests") }

    /// nil: no rollout yet, or a file that cannot be read. The next step makes a new one.
    static func load(_ dir: URL) -> FleetPlan.Rollout? {
        guard let d = try? Data(contentsOf: rollout(dir)) else { return nil }
        do { return try JSONDecoder().decode(FleetPlan.Rollout.self, from: d) } catch {
            UpdateWorker.log("rollout.json cannot be read, so the desk starts it again: \(error)")
            return nil
        }
    }

    static func save(_ r: FleetPlan.Rollout, _ dir: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(r).write(to: rollout(dir), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rollout(dir).path)
    }

    /// The command line: asks the desk. The desk also takes a request that was made while it did not run.
    static func add(_ r: FleetPlan.Request, _ dir: URL) throws {
        let fd = open(requests(dir).path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw UpdateError("cannot write \(requests(dir).path): \(String(cString: strerror(errno)))") }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try h.write(contentsOf: Data((r.line + "\n").utf8))
    }

    /// The desk: takes every request, each one only once.
    static func take(_ dir: URL) -> [FleetPlan.Request] {
        let taken = dir.appendingPathComponent("update-requests.taken")
        guard rename(requests(dir).path, taken.path) == 0 else { return [] }
        defer { try? FileManager.default.removeItem(at: taken) }
        let text = (try? String(contentsOf: taken, encoding: .utf8)) ?? ""
        var out: [FleetPlan.Request] = []
        for r in text.split(separator: "\n").compactMap(FleetPlan.Request.init) where !out.contains(r) { out.append(r) }
        return out
    }
}

/// The blocking steps that build and install the relay on this Mac and the iPhone app: run them off
/// the main thread. Each one takes only a tree that `UpdateWorker` has verified and extracted.
struct FleetSteps {
    typealias Outcome = FleetPlan.Outcome
    let source: UpdateLogic.Source
    let stamped: String?
    let target: FleetPlan.Target
    /// The checks passed, and the work starts.
    let began: () -> Void
    /// False: the desk works on a request, or a key change runs.
    var idle: () -> Bool = { PollGate.shared.isIdle }
    /// `FleetPlan.phoneHold` of every relay, asked now.
    let phoneHold: () -> String?
    /// Runs a tool, as `UpdateWorker.spawn`. A test gives another one.
    var spawn: (_ path: String, _ args: [String], _ env: [String: String], _ cwd: String?, _ timeout: TimeInterval, _ echo: Bool)
        -> (status: Int32, output: String) = { path, args, env, cwd, timeout, echo in
            let r = UpdateWorker.spawn(path, args, env: env, cwd: cwd, timeout: timeout, echo: echo)
            return (r.status, r.output)
        }

    /// True when a tool is in the folders where the scripts look.
    var has: (String) -> Bool = { tool in
        UpdateWorker.toolPath.split(separator: ":").contains { FileManager.default.isExecutableFile(atPath: "\($0)/\(tool)") }
    }

    private static let logNext = "Look at ~/Library/Logs/agent-sign-desk.log"
    private static let open = "Waits for an open request or a key change"
    private static let earlier = "Waits for a step that ran when the desk stopped"
    private var fm: FileManager { .default }
    private var home: URL { UpdateWorker.home }
    static var buildEnvURL: URL { UpdateWorker.home.appendingPathComponent(".config/agent-sign/build.env") }
    /// Where a signed iPhone app waits for the iPhone.
    static var phoneDir: URL { UpdateWorker.configDir.appendingPathComponent("iphone", isDirectory: true) }

    private func run(_ path: String, _ args: [String], timeout: TimeInterval = 60) -> (status: Int32, output: String) {
        spawn(path, args, UpdateWorker.cleanEnv(agent: false), nil, timeout, false)
    }


    /// Holds the process group of the script that runs.
    static var scriptURL: URL { UpdateWorker.configDir.appendingPathComponent("update-script") }

    /// True while a script that an earlier desk started still runs. A script lives on when the desk
    /// stops, and two installs of one relay can spoil the files that a rollback needs.
    private var earlierRuns: Bool {
        guard let text = try? String(contentsOf: Self.scriptURL, encoding: .utf8), let group = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), group > 1,
              let at = try? fm.attributesOfItem(atPath: Self.scriptURL.path)[.modificationDate] as? Date,
              // After this time the number can belong to another process.
              abs(at.timeIntervalSinceNow) < 2 * UpdateWorker.buildTimeout else { return false }
        return kill(-group, 0) == 0
    }

    /// Runs a script of the verified tree at low priority. The log gets its output. nil: it worked.
    /// Else its exit code, and its last line, which is the reason.
    private func script(_ tree: URL, _ name: String, _ args: [String], env more: [String: String] = [:]) -> (code: Int32, why: String)? {
        var env = UpdateWorker.cleanEnv(agent: false)
        env["AGENT_SIGN_COMMIT"] = target.commit
        env.merge(more) { $1 }
        UpdateWorker.log("running \(name) \(args.joined(separator: " "))")
        // The shell leads a process group of its own, and the script takes its place.
        defer { try? fm.removeItem(at: Self.scriptURL) }
        let r = spawn("/bin/sh", ["-c", #"echo $$ > "$0" && exec /usr/bin/nice -n 10 "$@""#, Self.scriptURL.path, tree.appendingPathComponent(name).path] + args,
                      env, tree.path, UpdateWorker.buildTimeout, true)
        if r.status == 0 { return nil }
        UpdateWorker.log("\(name) failed (\(r.status))")
        if r.output.hasPrefix("timed out after") { return (r.status, "it took more than \(Int(UpdateWorker.buildTimeout / 60)) minutes") }
        let why = FleetPlan.clean(r.output)
        return (r.status, why.isEmpty ? "exit code \(r.status)" : why)
    }

    /// Checks the release again, and gives `body` a clean extract of it.
    private func withTree(_ body: (URL) throws -> Outcome) -> Outcome {
        let work = fm.temporaryDirectory.appendingPathComponent("agent-sign-desk-fleet-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        do {
            let base = try UpdateWorker.trusted(source, stamped: stamped, commit: target.commit)
            try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let tree = work.appendingPathComponent("tree", isDirectory: true)
            try UpdateWorker.extract(base, commit: target.commit, into: tree)
            return try body(tree)
        } catch {
            UpdateWorker.log("\(UpdateError.text(error))")
            return .failed((error as? UpdateError)?.refused == true ? UpdateError.text(error) : "The release could not be prepared", next: Self.logNext)
        }
    }

    // MARK: The relay on this Mac

    private var relayBin: String { home.appendingPathComponent(".local/bin/agent-sign").path }

    /// The requests that wait on the relay. nil: it does not say.
    private func relayPending() -> Int? {
        let r = run(relayBin, ["status", "-run", home.appendingPathComponent(".local/state/agent-sign/run").path], timeout: 15)
        guard r.status == 0, let first = r.output.split(separator: "\n").first, first.hasPrefix("pending ") else { return nil }
        return Int(first.dropFirst("pending ".count))
    }

    private var byHand: String { "Update it by hand: ./install.sh --relay in \(source.repo)" }
    private var relayBusy: Bool { !idle() || (relayPending() ?? 0) > 0 }

    /// Builds the relay from the verified tree, and installs it with the script in that tree. The
    /// script keeps the old files, and puts them back when the new relay does not answer.
    func installMacRelay(daemons: String = "/Library/LaunchDaemons") -> Outcome {
        guard fm.fileExists(atPath: home.appendingPathComponent("Library/LaunchAgents/agent-sign.relay.plist").path) else {
            let root = ((try? fm.contentsOfDirectory(atPath: daemons)) ?? []).contains { $0.contains("agent-sign") }
            return .needsYou(root ? "The relay on this Mac runs as root, so the desk cannot update it" : "The desk did not find how the relay on this Mac is installed",
                             next: byHand)
        }
        guard has("go") else { return .needsYou("The relay on this Mac needs Go", next: "Run: brew install go") }
        if earlierRuns { return .waiting(Self.earlier) }
        if relayBusy { return .waiting(Self.open) }
        began()
        return withTree { tree in
            let bundle = tree.deletingLastPathComponent().appendingPathComponent("relay", isDirectory: true)
            if script(tree, "relay/deploy/build.sh", [bundle.path], env: ["GOOS": "darwin"]) != nil {
                return .failed("The build of the relay failed", next: Self.logNext)
            }
            if relayBusy { return .waiting(Self.open) }
            guard let (code, why) = script(tree, "relay/deploy/macos/install.sh", ["--update", "--from", bundle.path]) else { return .done }
            // The exit codes are in the script.
            switch code {
            case 3: return .stopped(.needsYou, "The desk cannot update the relay on this Mac: \(why)", next: "Start that relay. Then choose Retry")
            case 4: return .stopped(.needsYou, "The desk cannot update the relay on this Mac: \(why)", next: byHand)
            case 6: return .waiting(Self.open)
            case 7: return .stopped(.failed, "The relay on this Mac did not keep the update: \(why)", next: "Look at ~/Library/Logs/agent-sign.log. Then choose Retry")
            case 8: return .stopped(.needsYou, "The relay on this Mac does not run: \(why)", next: "Look at ~/Library/Logs/agent-sign.log. Then choose Retry")
            default: return .failed("The relay on this Mac did not take the update: \(why)", next: Self.logNext)
            }
        }
    }

    // MARK: The iPhone

    private func setup() -> FleetPlan.PhoneSetup {
        let dir = run("/usr/bin/xcode-select", ["-p"])
        return .init(xcode: dir.status == 0 && !dir.output.contains("CommandLineTools") && run("/usr/bin/xcodebuild", ["-version"]).status == 0,
                     xcodegen: has("xcodegen"),
                     settings: (try? String(contentsOf: Self.buildEnvURL, encoding: .utf8)).map(FleetPlan.settings),
                     identity: ["\"Apple Development", "\"iPhone Developer"].contains(where: run("/usr/bin/security", ["find-identity", "-v", "-p", "codesigning"]).output.contains),
                     battery: FleetPlan.battery(run("/usr/bin/pmset", ["-g", "batt"]).output))
    }

    private var buildEnv: [String: String] { ["AGENT_SIGN_BUILD_ENV": Self.buildEnvURL.path] }

    /// Builds and signs the app, and keeps it until the iPhone takes it.
    func buildPhone() -> Outcome {
        if let o = FleetPlan.blocked(setup()) { return o }
        if earlierRuns { return .waiting(Self.earlier) }
        began()
        return withTree { tree in
            let out = tree.deletingLastPathComponent().appendingPathComponent("iphone", isDirectory: true)
            if let (_, why) = script(tree, "app/build.sh", ["package", out.path], env: buildEnv) {
                return .failed("The build of the iPhone app failed: \(why)", next: Self.logNext)
            }
            guard let name = try fm.contentsOfDirectory(atPath: out.path).first(where: { $0.hasSuffix(".app") }) else {
                return .failed("The build made no iPhone app", next: Self.logNext)
            }
            try? fm.removeItem(at: Self.phoneDir)
            try fm.createDirectory(at: Self.phoneDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let app = Self.phoneDir.appendingPathComponent(name, isDirectory: true)
            try fm.moveItem(at: out.appendingPathComponent(name), to: app)
            let dates = (try? Data(contentsOf: app.appendingPathComponent("embedded.mobileprovision"))).flatMap(FleetPlan.profileDates)
            return .built(.init(commit: target.commit, path: app.path, profileMade: dates?.made, profileEnds: dates?.ends))
        }
    }

    /// Runs `devicectl` and returns the JSON it writes.
    private func devicectl(_ args: [String]) -> Data {
        let file = fm.temporaryDirectory.appendingPathComponent("agent-sign-desk-devices-\(UUID().uuidString).json")
        defer { try? fm.removeItem(at: file) }
        _ = run("/usr/bin/xcrun", ["devicectl"] + args + ["--quiet", "--json-output", file.path])
        return (try? Data(contentsOf: file)) ?? Data()
    }

    private func phoneBlock(_ device: String) -> Outcome? {
        if let o = FleetPlan.phoneBlock(devicectl(["list", "devices"]), device: device) { return o }
        return FleetPlan.isLocked(devicectl(["device", "info", "lockState", "--device", device])) ? .waiting(FleetPlan.phoneAway) : nil
    }

    /// The new app closes the one that runs, with its card. So no request may be open anywhere.
    private var phoneBusy: Outcome? { idle() ? phoneHold().map { .waiting($0) } : .waiting(Self.open) }

    /// Puts the kept app on the iPhone, when the iPhone is there and unlocked.
    func installPhone(_ b: FleetPlan.Build) -> Outcome {
        let env = (try? String(contentsOf: Self.buildEnvURL, encoding: .utf8)).map(FleetPlan.settings) ?? [:]
        guard let device = env["AGENT_SIGN_DEVICE"], !device.isEmpty, let bundle = env["AGENT_SIGN_BUNDLE_ID"], !bundle.isEmpty else {
            return FleetPlan.blocked(.init(settings: env)) ?? .waiting(FleetPlan.phoneAway)
        }
        if let o = phoneBlock(device) { return o }
        if earlierRuns { return .waiting(Self.earlier) }
        if let o = phoneBusy { return o }
        // The app waited on the disk. It must still be the one that the build signed.
        let info = (try? Data(contentsOf: URL(fileURLWithPath: b.path).appendingPathComponent("Info.plist")))
            .flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any] } ?? [:]
        guard info["CFBundleIdentifier"] as? String == bundle, run("/usr/bin/codesign", ["--verify", "--deep", "--strict", b.path]).status == 0 else {
            return .failed("The built iPhone app is damaged", next: nil)
        }
        began()
        let o = withTree { tree in
            // The steps before took some time. A request that came meanwhile goes first.
            if let o = phoneBusy { return o }
            return script(tree, "app/build.sh", ["deploy", b.path], env: buildEnv)
                .map { .failed("The iPhone did not take the app: \($0.why)", next: Self.logNext) } ?? .done
        }
        if case .waiting = o { return o }
        guard o == .done else { return phoneBlock(device) ?? o }
        let want = "\(info["CFBundleShortVersionString"] as? String ?? "") (\(info["CFBundleVersion"] as? String ?? ""))"
        if let got = FleetPlan.installedApp(devicectl(["device", "info", "apps", "--device", device]), bundleID: bundle), got != want {
            return .failed("The iPhone has version \(got), not \(want)", next: Self.logNext)
        }
        try? fm.removeItem(at: Self.phoneDir)
        return .done
    }
}

/// The real side effects of `FleetState`.
@MainActor
final class DeskFleet: FleetWorker {
    private let store: DeskStore
    private let updater: Updater
    private var version: String?
    private var saveFailed = false

    init(store: DeskStore, updater: Updater) {
        self.store = store
        self.updater = updater
    }

    var now: Date { Date() }
    var automatic: Bool { UserDefaults.standard.bool(forKey: Updater.autoKey) }
    var target: FleetPlan.Target? { updater.target }
    var checked: Bool { updater.checked }
    var problem: String? { updater.unavailableReason ?? updater.checkProblem }
    func relays() -> [FleetPlan.Paired] { store.relays.map { .init(id: $0.rk, name: $0.name, local: $0.localURL != nil) } }

    private func client(_ id: String) throws -> RelayClient {
        guard let r = store.relays.first(where: { $0.rk == id }) else { throw RelayError("this Mac is no longer paired with it") }
        return RelayClient(relay: r, signer: try store.transport(), useLocal: true)
    }

    func status(_ relay: String) async throws -> RelayStatus { try await client(relay).status() }

    /// The stamp of a build by hand can be a short commit. Git knows the full one.
    func deskVersion() async -> String {
        if let version { return version }
        let release = updater.current.isEmpty ? "0.0.0" : updater.current
        guard let src = updater.source, let stamped = updater.runningCommit else { return "\(release)+dev" }
        let commit = await Task.detached { try? UpdateWorker.base(src, stamped: stamped).commit }.value
        let v = commit.flatMap { ReleaseVersion("\(release)+\($0)") }?.text
        version = v
        return v ?? "\(release)+dev"
    }

    func crashed(_ t: FleetPlan.Target) -> Bool { UpdateWorker.failedCommit() == t.commit }

    func standing(_ k: FleetPlan.Kind, commit: String, _ t: FleetPlan.Target) async -> FleetPlan.Standing {
        guard let src = updater.source else { return .unknown }
        return await Task.detached { UpdateWorker.standing(src, k, commit: commit, target: t.commit) }.value
    }

    func check() async { await updater.check() }

    /// Asks every relay at the same time.
    func phoneHold() async -> String? {
        let asks = store.relays.map { r in (r.name, Task { try? await status(r.rk) }) }
        var open: [(name: String, pending: Int?)] = []
        for (name, ask) in asks { if let s = await ask.value { open.append((name, s.pending)) } }
        return FleetPlan.phoneHold(open)
    }

    /// The same for a step that blocks its thread. Never call it on the main thread.
    private nonisolated func waitForPhoneHold() -> String? {
        final class Box: @unchecked Sendable { var why: String? }
        let box = Box(), done = DispatchSemaphore(value: 0)
        Task { @MainActor in
            box.why = await phoneHold()
            done.signal()
        }
        done.wait()
        return box.why
    }

    func run(_ a: FleetPlan.Action, _ t: FleetPlan.Target, began: @escaping @MainActor () -> Void) async -> FleetPlan.Outcome {
        switch a {
        case .ask(let id):
            do {
                _ = try await client(id).requestUpdate()
                return .done
            } catch let e as RelayError where !e.unreachable {
                return .failed(e.description, next: nil)
            } catch {
                return .waiting("The relay did not answer")
            }
        case .installDesk:
            return await installDesk(t, began)
        case .installMacRelay, .buildPhone, .installPhone:
            guard let src = updater.source else { return .failed(updater.unavailableReason ?? "Updates do not work", next: nil) }
            let steps = FleetSteps(source: src, stamped: updater.stamped, target: t, began: { Task { @MainActor in began() } },
                                   phoneHold: { self.waitForPhoneHold() })
            return await withCheckedContinuation { c in
                // These steps block for minutes: off Swift's own threads.
                DispatchQueue.global(qos: .utility).async {
                    switch a {
                    case .installMacRelay: c.resume(returning: steps.installMacRelay())
                    case .installPhone(let b): c.resume(returning: steps.installPhone(b))
                    default: c.resume(returning: steps.buildPhone())
                    }
                }
            }
        }
    }

    private func installDesk(_ t: FleetPlan.Target, _ began: () -> Void) async -> FleetPlan.Outcome {
        for _ in 0..<300 where updater.busy { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        if updater.installedCommit != nil { return .needsYou("The new version is installed", next: "Quit and open Agent Sign Desk") }
        if updater.busy { return .waiting("Waits for a check that runs") }
        began()
        switch await updater.installDesk(t.commit) {
        case .installed: return .done
        case .deferred: return .waiting("Installs when the approval card closes and no key change runs")
        case .failed:
            switch updater.phase {
            case .refused(let why), .failed(let why): return .failed(why, next: "Look at ~/Library/Logs/agent-sign-desk.log")
            default: return .failed(updater.unavailableReason ?? "The install did not start", next: nil)
            }
        }
    }

    func requests() -> [FleetPlan.Request] { FleetFiles.take(store.dir) }
    func load() -> FleetPlan.Rollout? { FleetFiles.load(store.dir) }

    func save(_ r: FleetPlan.Rollout) {
        do {
            try FleetFiles.save(r, store.dir)
            saveFailed = false
        } catch {
            if !saveFailed { log("cannot write rollout.json: \(error.localizedDescription)") }
            saveFailed = true
        }
        // The window shows this line. It is empty while the iPhone is up to date.
        let note = r.parts.first { $0.id == FleetPlan.phoneID && $0.state != .current }.map { "iPhone app: \(FleetPlan.words($0))" }
        if updater.phoneNote != note { updater.phoneNote = note }
    }

    func log(_ line: String) { UpdateWorker.log(line) }
}

extension UpdateWorker {
    /// How a part at `commit` stands to `target`, from the desk's clone.
    static func standing(_ s: UpdateLogic.Source, _ k: FleetPlan.Kind, commit: String, target: String) -> FleetPlan.Standing {
        guard UpdateLogic.isCommit(commit), UpdateLogic.isCommit(target),
              git(s, ["cat-file", "-e", "\(commit)^{commit}"]).status == 0 else { return .unknown }
        // A newer commit than the target: never a step back.
        if git(s, ["merge-base", "--is-ancestor", target, commit]).status == 0 { return .current }
        return changed(s, from: commit, to: target, paths: FleetPlan.paths(k)).map { $0 ? .behind : .current } ?? .unknown
    }
}
#endif
