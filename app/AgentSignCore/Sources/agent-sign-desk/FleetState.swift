#if os(macOS)
import AgentSignCore
import AppKit
import Foundation

/// The side effects of an update of every part. `DeskFleet` does them for real.
@MainActor
protocol FleetWorker: AnyObject {
    var now: Date { get }
    /// "Install updates automatically".
    var automatic: Bool { get }
    /// "Check for updates automatically". False: only a click may contact the source.
    var checksByItself: Bool { get }
    /// How the iPhone gets a new version.
    var delivery: PhoneDelivery { get }
    /// When the first of the certificate and the profiles for TestFlight ends. nil: not known.
    func signingEnds() async -> Date?
    /// The newest release that the desk has verified.
    var target: FleetPlan.Target? { get }
    /// This process has checked the branch, and the last check that ended did not refuse it.
    var checked: Bool { get }
    /// Why the desk cannot find a newer release now, and the raw text about it.
    var trouble: FleetPlan.Trouble? { get }
    var problem: String? { get }
    func relays() -> [FleetPlan.Paired]
    func status(_ relay: String) async throws -> RelayStatus
    /// The running desk, as `ReleaseVersion.text`.
    func deskVersion() async -> String
    /// This target crashed at launch, and the desk rolled it back.
    func crashed(_ t: FleetPlan.Target) -> Bool
    func standing(_ k: FleetPlan.Kind, commit: String, _ t: FleetPlan.Target) async -> FleetPlan.Standing
    /// Looks for a newer release now, after a check that runs already.
    func check() async
    /// Runs one action to its end. `began`: the checks before a step of it passed, and it starts.
    /// It gives false when an upload must not start: a newer release came, or the start is not saved.
    func run(_ a: FleetPlan.Action, _ t: FleetPlan.Target, began: @escaping @MainActor (FleetPlan.Reason) -> Bool) async -> FleetPlan.Outcome
    /// What the command line asked since the last call.
    func requests() -> [FleetPlan.Request]
    func load() -> FleetPlan.Rollout?
    /// False: the disk does not have it.
    func save(_ r: FleetPlan.Rollout) -> Bool
    func log(_ line: String)
}

/// Keeps every part on the same release (`FleetPlan`), and holds what a screen shows: one line for
/// the whole system, one row for each part, and the actions. Use it on the main thread only.
@MainActor
final class FleetState: ObservableObject {
    @Published private(set) var overall = ""
    @Published private(set) var parts: [FleetPlan.Part] = []
    /// The devices that each relay names, by rk. Each relay's own claim.
    @Published private(set) var devices: [String: [RelayStatus.Device]] = [:]

    static let tickTime: TimeInterval = 5
    /// How often a relay is asked for its status: while its update runs, and at other times.
    static let busyPoll: TimeInterval = 5, idlePoll: TimeInterval = 60
    /// A longer time between two ticks means that the Mac slept.
    static let sleepGap: TimeInterval = 60
    /// The least time between two checks that the version of a relay starts.
    static let lookGap: TimeInterval = 600

    private struct Look {
        var at: Date
        var answer = FleetPlan.Answer.none
        /// The last status, kept while the relay is away.
        var status: RelayStatus?
    }

    private let worker: FleetWorker
    private(set) var rollout: FleetPlan.Rollout
    private var looks: [String: Look] = [:]
    private var asking: [String: Task<Void, Never>] = [:]
    private var running: [String: Task<Void, Never>] = [:]
    /// Results of `standing`: git runs only once for each pair of commits.
    private var standings: [String: (FleetPlan.Standing, Date)] = [:]
    /// The commits of relays that are not in the desk's clone, and when the desk saw each one first.
    private var strange: [String: Date] = [:]
    /// The check for them that runs, when the last one started, and when the last good one started.
    private var lookup: Task<Void, Never>?
    private var looked: Date?, lookedWell: Date?
    /// Counts the results, so that a step never works with what the desk saw before one.
    private var results = 0
    private var ticking = false
    private var lastTick: Date?
    private var loop: Task<Void, Never>?

    init(worker: FleetWorker) {
        self.worker = worker
        rollout = worker.load() ?? FleetPlan.Rollout()
        show()
    }

    // MARK: Actions

    /// Looks for a newer release, then updates every part that is behind.
    func updateAll() {
        Task {
            await worker.check()
            change {
                FleetPlan.take(worker.target, &$0)
                FleetPlan.updateAll(&$0)
            }
            await tick()
        }
    }

    /// Tries one part again now, by its name or ID. False: there is no such part.
    @discardableResult
    func retry(_ part: String) -> Bool {
        var found = false
        change { found = FleetPlan.retry(part, in: &$0) }
        if found { Task { await tick() } }
        return found
    }

    /// Sends the kept iPhone app to TestFlight: the owner is there for Touch ID. False: no app waits,
    /// or there is no key.
    @discardableResult
    func sendPhone() -> Bool {
        var found = false
        change { found = FleetPlan.sendPhone(&$0, worker.delivery) }
        if found { Task { await tick() } }
        return found
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(nanoseconds: UInt64(Self.tickTime * 1_000_000_000))
            }
        }
    }

    // MARK: One tick

    /// One look at every part, and one step of the plan. It does not wait for the relays or for the
    /// actions: they run beside it.
    func tick() async {
        guard !ticking else { return }
        ticking = true
        defer { ticking = false }
        let now = worker.now
        if let last = lastTick, now.timeIntervalSince(last) > Self.sleepGap {
            change { FleetPlan.slept(now.timeIntervalSince(last), &$0) }
        }
        lastTick = now
        for r in worker.requests() {
            switch r {
            case .all: updateAll()
            case .upload: if !sendPhone() { worker.log("no iPhone app waits for an upload, or there is no upload key") }
            case .retry(let part): if !retry(part) { worker.log("no part with the name \(part)") }
            }
        }
        let relays = worker.relays()
        looks = looks.filter { id, _ in relays.contains { $0.id == id } }
        for r in relays { ask(r, now) }
        var seen: [FleetPlan.Seen]
        var count: Int
        var target: FleetPlan.Target?
        repeat {
            (count, target) = (results, worker.target)
            seen = await see(relays, now)
        } while count != results || target != worker.target
        let known = looks.compactMapValues { $0.status?.devices }
        if devices != known { devices = known }
        var actions: [FleetPlan.Action] = []
        change {
            ($0.trouble, $0.problem) = (worker.trouble, worker.problem)
            actions = FleetPlan.step(&$0, target: target, seen: seen, automatic: worker.automatic, checked: worker.checked, delivery: worker.delivery,
                                     running: Set(running.keys), now: now)
        }
        for a in actions { run(a) }
    }

    /// For tests: waits for the questions, and for the actions until only `asleep` of them run.
    func settle(_ asleep: () -> Int) async {
        while !asking.isEmpty || lookup != nil || running.count > asleep() { await Task.yield() }
    }

    private func ask(_ r: FleetPlan.Paired, _ now: Date) {
        let busy = rollout.parts.contains { $0.id == r.id && $0.since != nil }
        // A clock that went back must not stop the questions.
        if let l = looks[r.id], abs(now.timeIntervalSince(l.at)) < (busy ? Self.busyPoll : Self.idlePoll) - 1 { return }
        guard asking[r.id] == nil else { return }
        var look = looks[r.id] ?? Look(at: now)
        look.at = now
        looks[r.id] = look
        asking[r.id] = Task {
            do {
                look.status = try await worker.status(r.id)
                look.answer = .yes
            } catch let e as RelayError where !e.unreachable && !e.unsigned {
                // An unsigned answer comes from a proxy in front of a relay that does not run.
                look.answer = .error(e.description)
            } catch {
                look.answer = .away
            }
            asking[r.id] = nil
            if looks[r.id] != nil { looks[r.id] = look }
        }
    }

    private func run(_ a: FleetPlan.Action) {
        guard let t = rollout.target, running[a.part] == nil else { return }
        running[a.part] = Task {
            let o = await worker.run(a, t) { self.began(a, $0) }
            running[a.part] = nil
            results += 1
            change { FleetPlan.apply(o, of: a, for: t, to: &$0, now: worker.now) }
        }
    }

    private func began(_ a: FleetPlan.Action, _ step: FleetPlan.Reason) -> Bool {
        let old = rollout
        var ok = false
        let saved = change { ok = FleetPlan.began(a, step, in: &$0, now: worker.now) }
        // The upload does not start, so the desk must not believe later that Apple can have the file.
        if case .uploadPhone = a, !saved { rollout = old }
        return ok && saved
    }

    private func see(_ relays: [FleetPlan.Paired], _ now: Date) async -> [FleetPlan.Seen] {
        let t = worker.target ?? rollout.target
        let looks = self.looks
        func part(_ id: String) -> FleetPlan.Part? { rollout.parts.first { $0.id == id } }
        func add(_ s: FleetPlan.Seen) async {
            var s = s
            s.standing = await standing(s.kind, s.version.isEmpty ? part(s.id)?.version ?? "" : s.version, t, now)
            out.append(s)
        }
        var out: [FleetPlan.Seen] = []
        for r in relays {
            let l = looks[r.id], st = l?.status
            let kind = st.map { $0.update.mode == "local" && r.local ? FleetPlan.Kind.macRelay : .relay }
                ?? part(r.id)?.kind ?? (r.local ? .macRelay : .relay)
            var s = FleetPlan.Seen(id: r.id, name: r.name, kind: kind, answer: l?.answer ?? .none, update: st?.update)
            if let st { s.version = (ReleaseVersion("\(st.version)+\(st.commit)") ?? ReleaseVersion("\(st.version)+dev"))?.text ?? "" }
            await add(s)
            if l?.answer == .yes, st?.update.mode == "on", let c = ReleaseVersion(s.version)?.commit, out[out.count - 1].standing == .unknown {
                out[out.count - 1].looking = look(for: c, now)
            }
        }
        var desk = FleetPlan.Seen(id: FleetPlan.deskID, name: "Agent Sign Desk", kind: .desk, version: await worker.deskVersion())
        desk.crashed = t.map(worker.crashed) ?? false
        await add(desk)
        // The iPhone has a row while a relay knows it. A relay that did not answer yet can know it.
        let known = relays.compactMap { looks[$0.id]?.status }
        let old = part(FleetPlan.phoneID), phone = FleetPlan.phone(in: known.flatMap(\.devices), old)
        if phone != nil || (old != nil && known.count < relays.count) {
            var s = FleetPlan.Seen(id: FleetPlan.phoneID, name: "iPhone", kind: .phone, version: phone.map { FleetPlan.phoneVersion($0, old, t) } ?? "",
                                   device: phone?.device)
            (s.channel, s.build, s.ends) = (phone?.channel, phone?.build, phone?.ends.flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil })
            if let u = old?.upload { s.uploaded = await standing(.phone, "\(u.release)+\(u.commit)", t, now) }
            if worker.delivery.channel == .testflight { s.signingEnds = await worker.signingEnds() }
            await add(s)
        }
        return out
    }

    /// A relay can install a release before this desk looks for it. True until a good check after the
    /// first report of `commit` ended. The report starts only that check.
    private func look(for commit: String, _ now: Date) -> Bool {
        let first = strange[commit] ?? now
        strange[commit] = first
        if let at = lookedWell, at >= first { return false }
        guard worker.checksByItself || lookup != nil else { return false }
        if lookup == nil, looked.map({ abs(now.timeIntervalSince($0)) >= Self.lookGap }) ?? true {
            looked = now
            lookup = Task {
                await worker.check()
                if worker.problem == nil { lookedWell = now }
                // What was not in the clone can be there now.
                standings = standings.filter { $0.value.0 != .unknown }
                lookup = nil
            }
        }
        return true
    }

    private func standing(_ k: FleetPlan.Kind, _ version: String, _ t: FleetPlan.Target?, _ now: Date) async -> FleetPlan.Standing {
        guard let t, let c = ReleaseVersion(version)?.commit else { return .unknown }
        if c == t.commit { return .current }
        let key = "\(k) \(c) \(t.commit)"
        // A commit that is not in the clone can come with a later fetch.
        if let (s, at) = standings[key], s != .unknown || abs(now.timeIntervalSince(at)) < 600 { return s }
        let s = await worker.standing(k, commit: c, t)
        standings[key] = (s, now)
        return s
    }

    // MARK: Changes

    /// Every change of the rollout goes through here: it is saved before anything else happens, and
    /// the log gets one line for each part with another state. False: the disk does not have the change.
    @discardableResult
    private func change(_ body: (inout FleetPlan.Rollout) -> Void) -> Bool {
        let old = rollout
        body(&rollout)
        var saved = true
        if rollout != old {
            saved = worker.save(rollout)
            for p in rollout.parts {
                let q = old.parts.first { $0.id == p.id }
                if q?.state != p.state || q?.detail != p.detail { worker.log("\(p.name) \(FleetPlan.label(p.version)): \(FleetPlan.words(p))") }
            }
        }
        show()
        return saved
    }

    /// Publishes only a changed value. The setting changes the text without a change of the rollout.
    private func show() {
        let text = FleetPlan.overall(rollout, automatic: worker.automatic, delivery: worker.delivery, now: worker.now).title
        if overall != text { overall = text }
        if parts != rollout.parts { parts = rollout.parts }
    }
}
#endif
