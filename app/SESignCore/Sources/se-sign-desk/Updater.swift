import Foundation
#if os(macOS)
import AppKit
import CryptoKit
import Security
#endif

/// The pure parts of the updater: versions, the release to install, and the .sha256 line.
/// Foundation only, so they build on Linux too.
enum UpdateLogic {
    static let tagPrefix = "desk-v"
    static let zipName = "SE-Sign-Desk.zip"
    static let shaName = "SE-Sign-Desk.zip.sha256"

    struct Release: Equatable {
        let tag: String
        let version: String
        let zipURL: URL
        let shaURL: URL
        let zipSize: Int
    }

    /// "X.Y.Z" with three plain numbers, no pre-release, no build part. nil for anything else.
    static func version(_ s: String) -> [Int]? {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var out: [Int] = []
        for p in parts {
            guard !p.isEmpty, p.count <= 9, p.allSatisfy({ $0.isASCII && $0.isNumber }),
                  p == "0" || !p.hasPrefix("0"), let n = Int(p) else { return nil }
            out.append(n)
        }
        return out
    }

    /// True only when both are valid versions and `a` is greater than `b`.
    static func isNewer(_ a: String, than b: String) -> Bool {
        guard let x = version(a), let y = version(b) else { return false }
        return y.lexicographicallyPrecedes(x)
    }

    /// A Developer ID team: 10 upper-case letters or digits.
    static func isTeamID(_ s: String) -> Bool {
        s.count == 10 && s.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
    }

    /// "owner/name" with GitHub's characters only.
    static func isRepo(_ s: String) -> Bool {
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        let ok = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.allSatisfy(ok.contains) }
    }

    private struct APIRelease: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [APIAsset]
    }

    private struct APIAsset: Decodable {
        let name: String
        let browser_download_url: String
        let size: Int
    }

    /// From the JSON of GET /repos/<repo>/releases: the highest desk-vX.Y.Z release that is not
    /// a draft or a pre-release and has both assets at their expected URLs. nil: none.
    static func pickRelease(_ json: Data, repo: String) throws -> Release? {
        let list = try JSONDecoder().decode([APIRelease].self, from: json)
        var best: Release?
        for r in list where !r.draft && !r.prerelease && r.tag_name.hasPrefix(tagPrefix) {
            let v = String(r.tag_name.dropFirst(tagPrefix.count))
            guard version(v) != nil else { continue }
            let base = "https://github.com/\(repo)/releases/download/\(r.tag_name)/"
            guard let zip = r.assets.first(where: { $0.name == zipName }),
                  let sha = r.assets.first(where: { $0.name == shaName }),
                  zip.browser_download_url == base + zipName, sha.browser_download_url == base + shaName,
                  let zipURL = URL(string: zip.browser_download_url), let shaURL = URL(string: sha.browser_download_url)
            else { continue }
            if let b = best, !isNewer(v, than: b.version) { continue }
            best = Release(tag: r.tag_name, version: v, zipURL: zipURL, shaURL: shaURL, zipSize: zip.size)
        }
        return best
    }

    /// The hash from a .sha256 file: one line, "<64 hex>  <file>". nil for anything else.
    static func parseSHA256(_ text: String, file: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count == 1 else { return nil }
        let fields = lines[0].split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count == 2 else { return nil }
        let hex = fields[0].lowercased()
        var name = String(fields[1])
        if name.hasPrefix("*") { name.removeFirst() }
        guard name == file, hex.count == 64, hex.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        return hex
    }
}

#if os(macOS)
struct UpdateError: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }

    static func text(_ e: Error) -> String { (e as? UpdateError)?.description ?? e.localizedDescription }
}

/// Lets an update replace the app only between two polls: no approval card is open then, and
/// nothing is being signed. The poll loop and the updater share it. Thread-safe.
final class PollGate: @unchecked Sendable {
    static let shared = PollGate()
    private let lock = NSLock()
    private var polling = false
    private var held = false

    /// Before a poll. False: the updater holds the gate, skip this poll.
    func enterPoll() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if held { return false }
        polling = true
        return true
    }

    func leavePoll() {
        lock.lock(); defer { lock.unlock() }
        polling = false
    }

    /// For the updater. False: a poll (maybe with an approval card) is running.
    func tryHold() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if polling { return false }
        held = true
        return true
    }

    func release() {
        lock.lock(); defer { lock.unlock() }
        held = false
    }
}

/// Downloads one HTTPS URL to a file, with a size cap. Every redirect and the final URL must be
/// HTTPS on one of `hosts`, and the answer must be 200.
final class UpdateFetch: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let dest: URL
    private let cap: Int64
    private let hosts: Set<String>
    private var problem: String?
    private var moved = false
    private var cont: CheckedContinuation<Void, Error>?

    private init(dest: URL, cap: Int64, hosts: Set<String>) {
        self.dest = dest
        self.cap = cap
        self.hosts = hosts
        super.init()
    }

    static let apiHosts: Set<String> = ["api.github.com"]
    static let assetHosts: Set<String> = ["github.com", "objects.githubusercontent.com", "release-assets.githubusercontent.com"]

    private func allowed(_ u: URL?) -> Bool {
        guard let u, u.scheme == "https", let h = u.host else { return false }
        return hosts.contains(h)
    }

    static func file(_ url: URL, to dest: URL, cap: Int64, hosts: Set<String>, accept: String, agent: String) async throws {
        let f = UpdateFetch(dest: dest, cap: cap, hosts: hosts)
        guard f.allowed(url) else { throw UpdateError("refused URL \(url.absoluteString)") }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 600
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: cfg, delegate: f, delegateQueue: q)
        var req = URLRequest(url: url)
        req.setValue(agent, forHTTPHeaderField: "User-Agent")
        req.setValue(accept, forHTTPHeaderField: "Accept")
        let request = req
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            // On the delegate queue, so the continuation is set before any callback.
            q.addOperation {
                f.cont = c
                session.downloadTask(with: request).resume()
            }
        }
    }

    static func data(_ url: URL, cap: Int64, hosts: Set<String>, accept: String, agent: String) async throws -> Data {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("se-sign-desk-fetch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try await file(url, to: tmp, cap: cap, hosts: hosts, accept: accept, agent: agent)
        return try Data(contentsOf: tmp)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        if allowed(request.url) {
            completionHandler(request)
        } else {
            problem = "refused redirect to \(request.url?.absoluteString ?? "?")"
            completionHandler(nil)
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > cap || totalBytesExpectedToWrite > cap {
            problem = "the download is larger than \(cap) bytes"
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard problem == nil else { return }
        guard let http = downloadTask.response as? HTTPURLResponse else { problem = "no HTTP answer"; return }
        guard http.statusCode == 200 else { problem = "HTTP \(http.statusCode) from \(http.url?.host ?? "?")"; return }
        guard allowed(http.url) else { problem = "refused final URL \(http.url?.absoluteString ?? "?")"; return }
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path))?[.size] as? Int64
        guard let size, size <= cap else { problem = "the download is larger than \(cap) bytes"; return }
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            moved = true
        } catch {
            problem = "cannot keep the download: \(error.localizedDescription)"
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        guard let c = cont else { return }
        cont = nil
        if let problem {
            c.resume(throwing: UpdateError(problem))
        } else if let error {
            c.resume(throwing: UpdateError(error.localizedDescription))
        } else if !moved {
            c.resume(throwing: UpdateError("no file downloaded"))
        } else {
            c.resume()
        }
    }
}

/// The blocking steps of an update: run them off the main thread.
enum UpdateWorker {
    static let bundleID = "se-sign.desk"
    static let appName = "SE Sign Desk.app"
    static let zipCap: Int64 = 200 * 1024 * 1024

    static func log(_ s: String) { print("update: \(s)") }

    /// Runs a tool with no input, and returns its status and its output (stdout and stderr).
    static func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func latest(repo: String, agent: String) async throws -> UpdateLogic.Release? {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=50") else {
            throw UpdateError("bad repo \(repo)")
        }
        let json = try await UpdateFetch.data(url, cap: 5 * 1024 * 1024, hosts: UpdateFetch.apiHosts,
                                              accept: "application/vnd.github+json", agent: agent)
        do { return try UpdateLogic.pickRelease(json, repo: repo) } catch { throw UpdateError("cannot read the release list") }
    }

    /// Downloads the zip and its .sha256 into `work`, and checks the hash. Returns the zip.
    static func download(_ r: UpdateLogic.Release, work: URL, agent: String) async throws -> URL {
        guard r.zipSize > 0, Int64(r.zipSize) <= zipCap else { throw UpdateError("the zip size \(r.zipSize) is out of range") }
        let zip = work.appendingPathComponent(UpdateLogic.zipName)
        try await UpdateFetch.file(r.zipURL, to: zip, cap: zipCap, hosts: UpdateFetch.assetHosts,
                                   accept: "application/octet-stream", agent: agent)
        log("downloaded \(r.zipURL.absoluteString)")
        let shaData = try await UpdateFetch.data(r.shaURL, cap: 4096, hosts: UpdateFetch.assetHosts,
                                                 accept: "application/octet-stream", agent: agent)
        guard let want = UpdateLogic.parseSHA256(String(decoding: shaData, as: UTF8.self), file: UpdateLogic.zipName) else {
            throw UpdateError("bad \(UpdateLogic.shaName)")
        }
        let size = (try FileManager.default.attributesOfItem(atPath: zip.path)[.size] as? Int64) ?? -1
        guard size == Int64(r.zipSize) else { throw UpdateError("the zip has \(size) bytes, the release says \(r.zipSize)") }
        let got = try sha256(zip)
        guard got == want else { throw UpdateError("SHA-256 mismatch: got \(got), want \(want)") }
        log("SHA-256 ok: \(got)")
        return zip
    }

    static func sha256(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Unpacks the zip and checks the app in it. Returns the verified app.
    static func unpackAndVerify(zip: URL, work: URL, version: String, current: String, team: String) throws -> URL {
        let dir = work.appendingPathComponent("unpacked", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let x = run("/usr/bin/ditto", ["-x", "-k", zip.path, dir.path])
        guard x.status == 0 else { throw UpdateError("ditto could not unpack the zip: \(x.output)") }
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        guard names == [appName] else { throw UpdateError("the zip holds \(names), not only \(appName)") }
        let app = dir.appendingPathComponent(appName, isDirectory: true)
        let rv = try app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard rv.isDirectory == true, rv.isSymbolicLink != true else { throw UpdateError("\(appName) is not a folder") }
        log("unpacked \(appName)")
        try verify(app: app, version: version, current: current, team: team)
        return app
    }

    /// The new app must be validly signed by `team` with a Developer ID, be se-sign.desk, be
    /// `version` and newer than `current`, and be notarized.
    static func verify(app: URL, version: String, current: String, team: String) throws {
        try verifySignature(app: app, team: team)
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw UpdateError("cannot read the new Info.plist") }
        let id = info["CFBundleIdentifier"] as? String ?? ""
        guard id == bundleID else { throw UpdateError("the new app is \(id), not \(bundleID)") }
        let v = info["CFBundleShortVersionString"] as? String ?? ""
        guard v == version else { throw UpdateError("the new app is version \(v), the release says \(version)") }
        guard UpdateLogic.isNewer(v, than: current) else { throw UpdateError("version \(v) is not newer than \(current)") }
        log("bundle ok: \(id) \(v)")
        // The exit code alone passes when Gatekeeper is off ("override=security disabled").
        let s = run("/usr/sbin/spctl", ["--assess", "--type", "execute", "-vv", app.path])
        guard s.status == 0 else { throw UpdateError("Gatekeeper refused the new app: \(s.output)") }
        guard !s.output.contains("override=security disabled") else {
            throw UpdateError("Gatekeeper is disabled, so it cannot confirm the notarization")
        }
        guard s.output.contains("source=Notarized Developer ID") else {
            throw UpdateError("the new app is not notarized: \(s.output)")
        }
        log("spctl ok: notarized")
    }

    /// codesign --verify --deep --strict, then the Security framework: a Developer ID
    /// signature of `team`, and its Team ID.
    static func verifySignature(app: URL, team: String) throws {
        guard UpdateLogic.isTeamID(team) else { throw UpdateError("bad team ID") }
        let c = run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        guard c.status == 0 else { throw UpdateError("codesign refused the new app: \(c.output)") }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else {
            throw UpdateError("cannot read the new app's signature")
        }
        let reqText = "anchor apple generic and identifier \"\(bundleID)\""
            + " and certificate leaf[subject.OU] = \"\(team)\""
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and notarized"
        var req: SecRequirement?
        guard SecRequirementCreateWithString(reqText as CFString, [], &req) == errSecSuccess, let req else {
            throw UpdateError("cannot build the signing requirement")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        let st = SecStaticCodeCheckValidity(code, flags, req)
        guard st == errSecSuccess else { throw UpdateError("the new app is not signed by team \(team) with a Developer ID (\(st))") }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let got = dict[kSecCodeInfoTeamIdentifier as String] as? String
        else { throw UpdateError("the new app has no Team ID") }
        guard got == team else { throw UpdateError("the new app's Team ID is \(got), not \(team)") }
        log("signature ok: team \(got)")
    }

    /// Where a swap keeps the replaced app, next to the installed one.
    static func previousURL(for installed: URL) -> URL {
        installed.deletingLastPathComponent().appendingPathComponent(".se-sign-desk-previous.app", isDirectory: true)
    }

    /// Puts the new app in place of `installed`, and keeps the replaced app at `previousURL`.
    /// The copy next to the installed app gets the full checks again. On any error, the
    /// installed app stays.
    static func swap(new: URL, into installed: URL, version: String, current: String, team: String) throws {
        let fm = FileManager.default
        guard installed.pathExtension == "app" else { throw UpdateError("\(installed.path) is not an app") }
        let parent = installed.deletingLastPathComponent()
        guard fm.isWritableFile(atPath: parent.path), fm.isWritableFile(atPath: installed.path) else {
            throw UpdateError("cannot write \(installed.path)")
        }
        // Copy next to the installed app first, so the swap stays on one volume.
        let tag = UUID().uuidString
        let staged = parent.appendingPathComponent(".se-sign-desk-new-\(tag).app", isDirectory: true)
        let cp = run("/usr/bin/ditto", [new.path, staged.path])
        guard cp.status == 0 else {
            try? fm.removeItem(at: staged)
            throw UpdateError("cannot copy the new app: \(cp.output)")
        }
        do {
            // The copy is what runs next: check all of it again.
            try verify(app: staged, version: version, current: current, team: team)
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
        // One atomic step: after it, the new app is at `installed` and the old one at `staged`.
        let old: URL
        if renamex_np(staged.path, installed.path, UInt32(RENAME_SWAP)) == 0 {
            old = staged
        } else {
            let err = errno
            guard err == ENOTSUP else {
                try? fm.removeItem(at: staged)
                throw UpdateError("cannot swap in the new app: \(String(cString: strerror(err)))")
            }
            // The volume cannot swap: two renames, with a rollback.
            log("the volume cannot swap atomically: two renames")
            old = parent.appendingPathComponent(".se-sign-desk-old-\(tag).app", isDirectory: true)
            do {
                try fm.moveItem(at: installed, to: old)
            } catch {
                try? fm.removeItem(at: staged)
                throw error
            }
            do {
                try fm.moveItem(at: staged, to: installed)
            } catch {
                do { try fm.moveItem(at: old, to: installed) } catch {
                    log("ROLLBACK FAILED: the old app is at \(old.path)")
                }
                try? fm.removeItem(at: staged)
                throw UpdateError("cannot move the new app in place: \(error.localizedDescription)")
            }
        }
        log("replaced \(installed.path)")
        // Keep the old app, so the owner can restore it if the new one does not work.
        let previous = previousURL(for: installed)
        do {
            if fm.fileExists(atPath: previous.path) { try fm.removeItem(at: previous) }
            try fm.moveItem(at: old, to: previous)
            log("the previous version is at \(previous.path); to restore it, move it to \(installed.path)")
        } catch {
            log("the previous version is at \(old.path) (cannot move it to \(previous.path): \(error.localizedDescription))")
        }
    }
}

/// Checks GitHub for a new SE Sign Desk, and installs it after strict checks. Off by default.
/// Use it on the main thread only. The network and the tools run off the main thread.
@MainActor
final class Updater: ObservableObject {
    static let autoKey = "autoUpdate"
    static let checkInterval: TimeInterval = 6 * 3600
    static let retryInterval: TimeInterval = 5 * 60

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateLogic.Release)
        /// Ready, but an approval card was open. It tries again later.
        case waiting(UpdateLogic.Release)
        case installing(String)
        case failed(String)
    }

    enum Outcome { case installed, deferred, failed }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var lastChecked: Date?
    let current: String
    let repo: String
    let team: String
    /// nil: updates can work. Else why they cannot.
    let unavailableReason: String?
    /// The version this process put in place. Set: the swap is done and a restart is pending.
    @Published private(set) var installedVersion: String?
    private var nextAuto = Date().addingTimeInterval(60)
    private var loop: Task<Void, Never>?
    private var sawGoodPoll = false

    init() {
        let info = Bundle.main.infoDictionary ?? [:]
        let trim: (Any?) -> String = { ($0 as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        current = trim(info["CFBundleShortVersionString"]).isEmpty ? "0.0.0" : trim(info["CFBundleShortVersionString"])
        repo = trim(info["SESignUpdateRepo"])
        team = trim(info["SESignTeamID"])
        if team.isEmpty || !UpdateLogic.isTeamID(team) || !UpdateLogic.isRepo(repo) || UpdateLogic.version(current) == nil {
            unavailableReason = "Updates need a release build."
        } else if Bundle.main.bundleURL.pathExtension != "app" {
            unavailableReason = "Updates need the installed app."
        } else {
            unavailableReason = nil
        }
    }

    var canUpdate: Bool { unavailableReason == nil }
    /// A check compares against this: the newer of the running and the installed version.
    private var baseline: String { installedVersion ?? current }
    private var agent: String { "SE-Sign-Desk/\(current)" }

    var busy: Bool {
        switch phase {
        case .checking, .installing: return true
        default: return false
        }
    }

    /// The release that "Install and restart" installs.
    var available: UpdateLogic.Release? {
        if installedVersion != nil { return nil }
        switch phase {
        case .available(let r), .waiting(let r): return r
        default: return nil
        }
    }

    /// For Settings, for example: "Version 1.2.0. Up to date. Checked 10:42."
    var summary: String {
        var s = "Version \(current)."
        if let why = unavailableReason { return s + " " + why }
        if let v = installedVersion {
            return s + " Version \(v) is installed. Restart pending: quit and open SE Sign Desk to finish."
        }
        switch phase {
        case .idle: if lastChecked == nil { s += " Not checked yet." }
        case .checking: s += " Checking for updates."
        case .upToDate: s += " Up to date."
        case .available(let r): s += " Version \(r.version) is available."
        case .waiting(let r): s += " Version \(r.version) installs when the approval card closes."
        case .installing(let step): s += " Installing: \(step)."
        case .failed(let e): s += " Update failed: \(e)."
        }
        if let d = lastChecked { s += " Checked \(DeskState.Recent.timeFormat.string(from: d))." }
        return s
    }

    private func log(_ s: String) { UpdateWorker.log(s) }

    /// Starts the timer: the first automatic check 60 s after start, then every 6 h.
    func start() {
        guard loop == nil else { return }
        log(unavailableReason ?? "version \(current), automatic updates \(UserDefaults.standard.bool(forKey: Self.autoKey) ? "on" : "off")")
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self else { return }
                await self.tick()
            }
        }
    }

    private func tick() async {
        guard canUpdate, installedVersion == nil, UserDefaults.standard.bool(forKey: Self.autoKey), !busy,
              Date() >= nextAuto else { return }
        nextAuto = Date().addingTimeInterval(Self.checkInterval)
        guard let r = await check() else {
            if case .failed = phase { nextAuto = Date().addingTimeInterval(Self.retryInterval) }
            return
        }
        if await install(r) == .deferred { nextAuto = Date().addingTimeInterval(Self.retryInterval) }
    }

    /// Asks GitHub for the newest release. Returns it when it is newer than this app.
    @discardableResult
    func check() async -> UpdateLogic.Release? {
        guard canUpdate, !busy else { return nil }
        phase = .checking
        log("checking \(repo)")
        do {
            let r = try await UpdateWorker.latest(repo: repo, agent: agent)
            lastChecked = Date()
            if let r, UpdateLogic.isNewer(r.version, than: baseline) {
                log("version \(r.version) is available (\(r.tag))")
                phase = .available(r)
                return r
            }
            log("up to date (\(baseline))")
            phase = .upToDate
        } catch {
            lastChecked = Date()
            log("check failed: \(UpdateError.text(error))")
            phase = .failed(UpdateError.text(error))
        }
        return nil
    }

    /// Downloads, verifies, swaps, and restarts. Any failure leaves the installed app as it was.
    @discardableResult
    func install(_ r: UpdateLogic.Release) async -> Outcome {
        guard canUpdate, !busy else { return .failed }
        guard installedVersion == nil else {
            log("version \(installedVersion ?? "?") is installed and waits for a restart: no new install")
            return .failed
        }
        let installed = Bundle.main.bundleURL
        let cur = current, tm = team, ua = agent
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("se-sign-desk-update-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: work) }
        do {
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
            phase = .installing("downloading \(r.version)")
            log("installing \(r.tag) into \(installed.path)")
            let zip = try await UpdateWorker.download(r, work: work, agent: ua)
            phase = .installing("verifying")
            let app = try await Task.detached {
                try UpdateWorker.unpackAndVerify(zip: zip, work: work, version: r.version, current: cur, team: tm)
            }.value
            phase = .installing("waiting for the approval card to close")
            guard await holdGate() else {
                log("deferred: an approval card is open")
                phase = .waiting(r)
                return .deferred
            }
            phase = .installing("replacing the app")
            do {
                try await Task.detached {
                    try UpdateWorker.swap(new: app, into: installed, version: r.version, current: cur, team: tm)
                }.value
            } catch {
                PollGate.shared.release()
                throw error
            }
            installedVersion = r.version
            try? FileManager.default.removeItem(at: work)
            phase = .installing("restarting")
            restart(installed)
            return .installed
        } catch {
            log("install failed: \(UpdateError.text(error))")
            phase = .failed(UpdateError.text(error))
            return .failed
        }
    }

    /// After each poll. At the first poll that reaches a relay, this version works: delete the
    /// previous version that an update kept.
    func notePoll(reachable: [String: Bool]) {
        guard !sawGoodPoll, installedVersion == nil, reachable.values.contains(true) else { return }
        sawGoodPoll = true
        let installed = Bundle.main.bundleURL
        guard installed.pathExtension == "app" else { return }
        let previous = UpdateWorker.previousURL(for: installed)
        guard FileManager.default.fileExists(atPath: previous.path) else { return }
        Task.detached {
            do {
                try FileManager.default.removeItem(at: previous)
                UpdateWorker.log("this version works: deleted \(previous.path)")
            } catch {
                UpdateWorker.log("cannot delete \(previous.path): \(error.localizedDescription)")
            }
        }
    }

    /// Waits up to 30 s for the poll loop to be between two polls, then holds it there.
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

    /// When launchd runs this copy: it restarts the LaunchAgent with the new app. When the job is
    /// loaded but this is another copy: start the job, then quit. Without the LaunchAgent: open
    /// the new app after this copy quits.
    private func restart(_ app: URL) {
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
                self?.phase = .failed("Restart did not happen. Quit and open SE Sign Desk to finish")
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
        p.arguments = ["-c", "sleep 2; exec /usr/bin/open \"$1\"", "sh", app.path]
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
            phase = .failed("Installed. Quit and open SE Sign Desk to finish")
        }
    }
}
#endif
