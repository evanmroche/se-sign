import AgentSignCore
import AgentSignDeskUI
import Foundation
#if os(macOS)
import AppKit
import Combine
import CryptoKit
import LocalAuthentication

/// Keeps `DeskSnapshot.fleet` the same as the updater and the state of the parts, and lets the
/// buttons reach them. The screens know neither. Use it on the main thread only.
@MainActor
final class FleetFeed: NSObject {
    private let model: DeskModel
    private let updater: Updater
    private let fleet: FleetState
    private let store: DeskStore?
    private var changes: AnyCancellable?
    private var done: UpdateDone?
    private var signing: PhoneWay.Signing?
    private var repo: String?
    /// A command without the address could name the wrong source.
    private var knowsRepo = false
    private var readsPhone = false

    /// `store`: where the desk keeps the last update, and its name on each relay.
    init(model: DeskModel, updater: Updater, fleet: FleetState, store: DeskStore? = nil) {
        (self.model, self.updater, self.fleet, self.store) = (model, updater, fleet, store)
        done = store?.data.update
        super.init()
        let refresh = model.actions.refresh
        model.actions.refresh = { [unowned self] in
            refresh()
            update()
        }
        model.actions.check = { Task { await updater.check() } }
        model.actions.updateAll = { updater.updateAll?() }
        model.actions.retry = { fleet.retry($0) }
        model.actions.setAutomatic = { [unowned self] in
            UserDefaults.standard.set($0, forKey: DeskSettings.autoKey)
            update()
        }
        model.actions.setChecks = { [unowned self] in
            DeskSettings.setChecks($0)
            update()
        }
        model.actions.restart = { Task { await updater.restartNow() } }
        model.actions.sendPhone = { fleet.sendPhone() }
        // They say it before the change, so read them one turn later.
        changes = updater.objectWillChange.merge(with: fleet.objectWillChange, model.$snapshot.map(\.relays).removeDuplicates().map { _ in }).sink { [weak self] in
            Task { @MainActor in self?.update() }
        }
        // The setting can also change outside this app.
        NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged(_:)),
                                               name: UserDefaults.didChangeNotification, object: nil)
        setUpPhone()
        update()
    }

    @objc nonisolated private func defaultsChanged(_ n: Notification) {
        // UserDefaults posts this on the thread that made the change.
        Task { @MainActor [weak self] in self?.update() }
    }

    private func update() {
        let delivery = store.map { PhoneDelivery.load($0.dir) } ?? .init()
        var s = FleetSnapshot(updater, fleet, delivery)
        if let t = s.target, !s.parts.isEmpty, FleetText.allDone(s) {
            let new = UpdateDone.next(after: done, commit: t.commit, versions: Dictionary(s.parts.map { ($0.id, $0.version) }) { $1 }, now: Date())
            if new != done {
                done = new
                try? store?.updateData { $0.update = new }
            }
        }
        s.doneAt = done?.at
        s.doneParts = done?.changed ?? 0
        s.repo = repo
        s.checked = s.checked && knowsRepo
        if let store {
            s.otherDevices = OtherDevice.all(fleet.devices, relays: store.relays, device: store.device,
                                             phone: fleet.rollout.parts.first { $0.id == FleetPlan.phoneID }?.device)
            s.add(store.data.relays, away: Set(model.snapshot.relays.filter { $0.reachable == false }.map(\.rk)))
            s.phone.keyID = UploadKey(dir: store.dir).exists && delivery.upload != .off ? delivery.keyID : nil
        }
        s.phone.signing = signing
        s.phone.usesPassword = !LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        let settings = (try? String(contentsOf: FleetSteps.buildEnvURL, encoding: .utf8)).map(FleetPlan.settings)
        s.phone.hasSettings = settings != nil
        s.phone.appNumber = settings?["AGENT_SIGN_APPLE_ID"].flatMap { !$0.isEmpty && $0.allSatisfy { ("0"..."9").contains($0) } ? $0 : nil }
        s.phone.hasXcode = FileManager.default.fileExists(atPath: "/Applications/Xcode.app")
        model.set(\.fleet, s)
    }

    // MARK: The iPhone app

    private func setUpPhone() {
        readRepo()
        model.actions.readPhone = { [unowned self] in readPhone() }
        model.actions.showUpdateFile = { [unowned self] in
            let url = $0 == .buildSettings ? FleetSteps.buildEnvURL : PhoneDelivery.url(store?.dir ?? UpdateWorker.configDir)
            // The folder, when the file is missing.
            let there = FileManager.default.fileExists(atPath: url.path)
            NSWorkspace.shared.activateFileViewerSelecting([there ? url : url.deletingLastPathComponent()])
        }
        guard let store else { return }
        let key = UploadKey(dir: store.dir)
        func edit(_ work: () throws -> Void) -> String? {
            defer { update() }
            do { try work() } catch { return Self.words(error) }
            return nil
        }
        model.actions.setTestFlight = { on in
            edit {
                var d = PhoneDelivery.load(store.dir)
                d.channel = on ? .testflight : .xcode
                try d.save(store.dir)
            }
        }
        model.actions.removeUploadKey = { edit { try key.forget() } }
        model.actions.addUploadKey = { [unowned self] form in
            defer { update() }
            if let p = form.problem { return p }
            guard SecureEnclave.isAvailable else { return .noEnclave }
            guard PhoneDelivery.load(store.dir).readable else { return .damaged }
            do { try key.add(form.pem, id: form.keyID, issuer: form.issuer) } catch {
                UpdateWorker.log("the upload key was not saved")
                return .notSaved
            }
            return nil
        }
        model.actions.setSendsAlone = { [unowned self] on in
            defer { update() }
            // Touch ID blocks its thread.
            let failure = await Task.detached { () -> Error? in
                do { try on ? key.sendAlone(now: Date()) : key.askAgain() } catch { return error }
                return nil
            }.value
            guard let failure else { return nil }
            if on { return "It stays off. \(Self.words(failure))" }
            return PhoneDelivery.load(store.dir).auto ? "It stays on. \(Self.words(failure))"
                : "It is off, but the key is still open to programs on this Mac. Remove the key, and add it again."
        }
    }

    /// Our words only: the text of an error could hold a path.
    private static func words(_ e: Error) -> String {
        if let e = e as? LAError, [.userCancel, .appCancel, .systemCancel].contains(e.code) { return "Nobody confirmed it." }
        if e is LAError { return "Touch ID or the login password did not work." }
        if (e as? UpdateError)?.description == PhoneDelivery.damaged.description { return "Correct the file phone-delivery.json first, or delete it." }
        return "This Mac could not save the change."
    }

    /// Looks for the certificate and the profiles, off the main thread.
    private func readPhone() {
        guard !readsPhone, let source = updater.source else {
            if updater.source == nil { signing = .missing; update() }
            return
        }
        readsPhone = true
        let steps = FleetSteps(source: source, stamped: nil, target: .init(commit: "", release: ""), began: { _ in false }, phoneHold: { nil })
        Task { @MainActor in
            let ends = await Task.detached { steps.signingEnds() }.value
            readsPhone = false
            signing = PhoneWay.Signing(ends: ends, now: Date())
            update()
        }
    }

    /// The address of the source, for the command that turns updates on. Only when it is not the usual one.
    private func readRepo() {
        guard let source = updater.source else { return }
        Task { @MainActor in
            let url = await Task.detached { UpdateWorker.git(source, ["config", "--get", "remote.origin.url"]) }.value
            guard url.status == 0 else { return }
            (repo, knowsRepo) = (FleetText.publicSource(url.output), true)
            update()
        }
    }
}

extension PhoneWay.Signing {
    init(ends: Date?, now: Date) {
        guard let ends, ends > now else {
            self = .missing
            return
        }
        self = ends.timeIntervalSince(now) < FleetPlan.signingWarning ? .endsSoon(ends) : .ready
    }
}

extension OtherDevice {
    /// Every device on the relays but this Mac and the iPhone that has a row of its own. `device`: the
    /// name of this Mac on a relay from before the desk stored it. Names and versions are claims.
    static func all(_ devices: [String: [RelayStatus.Device]], relays: [Relay], device: String, phone: String?) -> [OtherDevice] {
        var newest: [String: RelayStatus.Device] = [:]
        for r in relays {
            for d in devices[r.rk] ?? [] where d.device != r.device ?? device && d.device != phone {
                guard let name = Claim(d.device, max: DeviceName.maxLength)?.text else { continue }
                if let old = newest[name], old.seen ?? 0 >= d.seen ?? 0 { continue }
                newest[name] = d
            }
        }
        return newest.sorted { $0.key < $1.key }.map { name, d in
            let phone = d.channel != nil || ["iphone", "ipad"].contains { name.lowercased().contains($0) }
            return OtherDevice(name: name, isMac: !phone, version: d.version.flatMap { ReleaseVersion($0) }?.text ?? "")
        }
    }
}

extension FleetSnapshot {
    @MainActor
    init(_ u: Updater, _ fleet: FleetState, _ delivery: PhoneDelivery) {
        self.init(fleet.rollout, automatic: DeskSettings.installs(), delivery: delivery, done: nil)
        release = ReleasePhase(u, parts)
        (version, checkedAt, busy, checked) = (u.current, u.lastChecked, u.busy, u.checked)
        if u.mismatchNote != nil { notes.insert(.mismatch) }
        if u.agentNote != nil { notes.insert(.startFile) }
        if u.signersNote != nil { notes.insert(.signers) }
        rawProblem = u.checkProblem ?? u.signersNote ?? ""
        checksByItself = DeskSettings.checks()
        isPreparing = u.isPreparing
        hasPrepared = u.checked && target != nil && u.prepared == target?.commit
    }
}

extension ReleasePhase {
    @MainActor
    init(_ u: Updater, _ parts: [PartSnapshot]) {
        self.init(u.phase, everChecked: u.lastChecked != nil, trouble: u.trouble, next: u.nextAuto, noRelay: parts.contains { $0.phase == .noRelay })
    }

    init(_ phase: Updater.Phase, everChecked: Bool, trouble: FleetPlan.Trouble?, next: Date, noRelay: Bool) {
        switch phase {
        case _ where trouble == .noSigners: self = .noSigners
        case _ where trouble == .unavailable: self = .unavailable
        case .checking: self = .checking
        case _ where trouble == .refused: self = .refused
        case _ where trouble == .rewritten: self = .rewritten
        case _ where noRelay: self = .stopped
        case .idle: self = everChecked ? .current : .unchecked
        case _ where trouble == .checkFailed: self = .checkFailed(next: next)
        case .upToDate: self = .current
        case .notRelease: self = .notARelease
        // After a good check, the install failed, or it skips a release that crashed here before. The
        // part says that.
        case .available, .waiting, .installing, .refused, .failed: self = .available
        }
    }
}

#endif

extension FleetSnapshot {
    /// What the disk knows. The command line has nothing more, and the window adds the rest.
    init(_ r: FleetPlan.Rollout, automatic: Bool, delivery: PhoneDelivery, done: UpdateDone?) {
        let parts = r.parts.map { PartSnapshot($0, target: r.target) }
        self.init(release: ReleasePhase(r, parts), target: r.target.map { .init(commit: $0.commit, release: $0.release) },
                  version: parts.first { $0.kind == .mac }?.version ?? "", doneAt: done?.at, doneParts: done?.changed ?? 0, automatic: automatic, parts: parts,
                  started: automatic || r.owner || r.parts.contains { $0.since != nil }, rawProblem: r.problem ?? "",
                  phone: PhoneWay(testFlight: delivery.channel == .testflight, readable: delivery.readable, sendsAlone: delivery.auto))
    }

    /// What the desk remembers about each relay. `away`: those that do not answer now.
    mutating func add(_ records: [String: RelayRecord], away: Set<String>) {
        for i in parts.indices where parts[i].kind == .relay || parts[i].kind == .macRelay {
            guard let r = records[parts[i].id] else { continue }
            parts[i].lastAnswer = r.lastAnswer
            guard away.contains(parts[i].id), let trouble = r.fault?.trouble(relay: parts[i].name) else { continue }
            parts[i].unpaired = trouble == .unpaired
            parts[i].troubleSince = r.fault?.since
            parts[i].trouble = CardText.trouble(trouble, relay: parts[i].name, .mac).fact
            if trouble == .relayIsNewer, newerRelay == nil { newerRelay = parts[i].name }
        }
    }
}

extension ReleasePhase {
    init(_ r: FleetPlan.Rollout, _ parts: [PartSnapshot]) {
        switch r.trouble {
        case .noSigners?: self = .noSigners
        case .unavailable?: self = .unavailable
        case .refused?: self = .refused
        case .rewritten?: self = .rewritten
        case _ where parts.contains { $0.phase == .noRelay }: self = .stopped
        case .checkFailed?: self = .checkFailed(next: nil)
        case nil: self = r.target == nil ? .unchecked : parts.contains { $0.kind == .mac && $0.state != .current } ? .available : .current
        }
    }
}

extension PartSnapshot {
    init(_ p: FleetPlan.Part, target: FleetPlan.Target?) {
        let kind: Kind
        switch p.kind {
        case .relay: kind = .relay
        case .macRelay: kind = .macRelay
        case .desk: kind = .mac
        case .phone: kind = .phone
        }
        let state: State
        switch p.state {
        case .current: state = .current
        case .waiting: state = .waiting
        case .updating: state = .updating
        case .failed: state = .failed
        case .needsYou: state = .needsYou
        }
        let phase: PartPhase
        if let r = p.reason {
            phase = PartPhase(r)
        } else if p.state != .current {
            phase = .notSeen
        } else if let target, ReleaseVersion(p.version)?.commit != target.commit {
            phase = .unchanged
        } else {
            phase = .current
        }
        // Apple's check has no try that runs here, so it counts from the upload.
        let started = p.since ?? (phase == .appleChecks ? p.upload?.sent : nil)
        self.init(id: p.id, name: p.name, kind: kind, version: p.version, state: state, phase: phase,
                  step: p.step.map { PartStep($0.number, of: $0.of) }, started: started, nextTry: p.nextTry,
                  ends: phase == .signing ? p.signingEnds : p.appEnds ?? p.profileEnds, updated: p.updated, failed: p.state == .current ? nil : p.failed,
                  stopped: p.stopped, build: p.build?.number ?? p.upload?.number, hasCopy: p.build?.ipa != nil, sent: p.upload?.sent, ready: p.upload?.ready,
                  rawReason: p.detail)
    }
}

extension PartPhase {
    /// With no default, so a new reason of the engine does not compile until it has a phase.
    init(_ r: FleetPlan.Reason) {
        switch r {
        case .noRelease: self = .noRelease
        case .unchecked: self = .unchecked
        case .queued: self = .queued
        case .noRelay: self = .noRelay
        case .behind: self = .behind
        case .asked: self = .asked
        case .checking: self = .checking
        case .unpacking: self = .unpacking
        case .building: self = .building
        case .installing: self = .installing
        case .testing: self = .testing
        case .restarting: self = .restarting
        case .request: self = .request
        case .notYet: self = .notYet
        case .away: self = .away
        case .error: self = .error
        case .local: self = .local
        case .off: self = .off
        case .unreadable: self = .unreadable
        case .timeout: self = .timeout
        case .failed: self = .failed
        case .wentBack: self = .wentBack
        case .interrupted: self = .interrupted
        case .unknown: self = .unknown
        case .ownBuild: self = .ownBuild
        case .restart: self = .restart
        case .noGo: self = .noGo
        case .asRoot: self = .asRoot
        case .notFound: self = .notFound
        case .locked: self = .locked
        case .battery: self = .battery
        case .notTrusted: self = .notTrusted
        case .noDevMode: self = .noDevMode
        case .noXcode: self = .noXcode
        case .noXcodeGen: self = .noXcodeGen
        case .noSettings: self = .noSettings
        case .noIdentity: self = .noIdentity
        case .checkingVersion: self = .checkingVersion
        case .notInstalled: self = .notInstalled
        case .notChosen: self = .notChosen
        case .expires: self = .expires
        case .ended: self = .ended
        case .archiving: self = .archiving
        case .ready: self = .ready
        case .sending: self = .sending
        case .appleChecks: self = .appleChecks
        case .inTestFlight: self = .inTestFlight
        case .sent: self = .sent
        case .appStore: self = .appStore
        case .noAnswer: self = .noAnswer
        case .refused: self = .refused
        case .noKey: self = .noKey
        case .badKey: self = .badKey
        case .keyClosed: self = .keyClosed
        case .agreement: self = .agreement
        case .signing: self = .signing
        case .badDelivery: self = .badDelivery
        }
    }
}
