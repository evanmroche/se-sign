#if os(macOS)
import AgentSignCore
import AgentSignDeskUI
import Combine
import Foundation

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
        model.actions.restart = { Task { await updater.restartNow() } }
        model.actions.sendPhone = { fleet.sendPhone() }
        // They say it before the change, so read them one turn later.
        changes = updater.objectWillChange.merge(with: fleet.objectWillChange).sink { [weak self] in
            Task { @MainActor in self?.update() }
        }
        // The setting can also change outside this app.
        NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged(_:)),
                                               name: UserDefaults.didChangeNotification, object: nil)
        update()
    }

    @objc nonisolated private func defaultsChanged(_ n: Notification) {
        // UserDefaults posts this on the thread that made the change.
        Task { @MainActor [weak self] in self?.update() }
    }

    private func update() {
        var s = FleetSnapshot(updater, fleet)
        if let t = s.target, !s.parts.isEmpty, s.parts.allSatisfy({ $0.state == .current }) {
            let new = UpdateDone.next(after: done, commit: t.commit, versions: Dictionary(s.parts.map { ($0.id, $0.version) }) { $1 }, now: Date())
            if new != done {
                done = new
                try? store?.updateData { $0.update = new }
            }
        }
        s.doneAt = done?.at
        s.doneParts = done?.changed ?? 0
        if let store {
            s.otherDevices = OtherDevice.all(fleet.devices, relays: store.relays, device: store.device,
                                             phone: fleet.rollout.parts.first { $0.id == FleetPlan.phoneID }?.device)
        }
        model.set(\.fleet, s)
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
    init(_ u: Updater, _ fleet: FleetState) {
        let target = fleet.rollout.target
        let parts = fleet.parts.map { PartSnapshot($0, target: target) }
        self.init(release: ReleasePhase(u, parts), target: target.map { .init(commit: $0.commit, release: $0.release) },
                  version: u.current, checkedAt: u.lastChecked, automatic: UserDefaults.standard.bool(forKey: DeskSettings.autoKey),
                  parts: parts, busy: u.busy, unavailable: u.unavailableReason, installable: u.available.map(UpdateLogic.short),
                  summary: u.summary, phoneNote: u.phoneNote)
        if u.mismatchNote != nil { notes.insert(.mismatch) }
        if u.agentNote != nil { notes.insert(.startFile) }
        if u.signersNote != nil { notes.insert(.signers) }
    }
}

extension ReleasePhase {
    @MainActor
    init(_ u: Updater, _ parts: [PartSnapshot]) {
        self.init(u.phase, everChecked: u.lastChecked != nil, trusted: u.checked, checkFailed: u.checkProblem != nil, canUpdate: u.canUpdate,
                  // Only a missing list of signers leaves a good source.json with no updates in an installed app.
                  noSigners: u.source != nil && Bundle.main.bundleURL.pathExtension == "app", next: u.nextAuto,
                  noRelay: parts.contains { $0.phase == .noRelay })
    }

    /// `trusted`: the last check did not refuse the branch. The engine has no own case for a
    /// rewritten history yet, so that is `refused` too.
    init(_ phase: Updater.Phase, everChecked: Bool, trusted: Bool, checkFailed: Bool, canUpdate: Bool, noSigners: Bool, next: Date,
         noRelay: Bool) {
        guard canUpdate else {
            self = noSigners ? .noSigners : .unavailable
            return
        }
        switch phase {
        case .checking: self = .checking
        case .refused where !trusted: self = .refused
        case _ where noRelay: self = .stopped
        case .idle: self = everChecked ? .current : .unchecked
        case .failed where checkFailed: self = .checkFailed(next: next)
        case .upToDate: self = .current
        case .notRelease: self = .notARelease
        // After a good check, the install failed, or it skips a release that crashed here before. The
        // part says that.
        case .available, .waiting, .installing, .refused, .failed: self = .available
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
        self.init(id: p.id, name: p.name, kind: kind, version: p.version, state: state, phase: phase,
                  step: p.step.map { PartStep($0.number, of: $0.of) }, started: p.since, nextTry: p.nextTry, ends: p.profileEnds,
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
#endif
