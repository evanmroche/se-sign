import AgentSignCore
import AgentSignDeskUI
import Foundation

/// The rules of an update of every part: the relays, this desk, and the iPhone app. What is behind,
/// the order, the states, the tries, and the texts. No side effects: `FleetState` runs the actions.
///
/// The versions that other parts report are for display and planning only. Each step checks the
/// release again before it builds or installs anything, and each relay checks it itself.
enum FleetPlan {
    enum Kind: String, Codable {
        case relay
        /// The relay on this Mac. The desk installs it.
        case macRelay = "mac_relay"
        case desk
        case phone
        var isRelay: Bool { self == .relay || self == .macRelay }
    }

    enum State: String, Codable {
        case current, waiting, updating, failed
        /// A person must do `Part.next`.
        case needsYou = "needs_you"
    }

    /// Why a part is in its state. The screens choose their words by it, never by the English text.
    enum Reason: String, Codable {
        // It works, or it waits for another part.
        case noRelease, unchecked, queued, noRelay, behind, asked, checking, unpacking, building, installing, testing, restarting
        /// An open request, an approval card, or a key change goes first.
        case request
        // It did not work, or a person must do something.
        case notYet, away, error, local, off, unreadable, timeout, failed, wentBack, interrupted, unknown, ownBuild
        /// The new desk is in place, and it did not restart.
        case restart
        case noGo, asRoot, notFound
        // The iPhone app.
        case locked, battery, notTrusted, noDevMode, noXcode, noXcodeGen, noSettings, noIdentity, checkingVersion
        /// The app is built, and the iPhone did not take it.
        case notInstalled
        /// build.env names no iPhone, so this Mac does not update it. It does not count.
        case notChosen
        /// The app on the iPhone stops soon, or stopped.
        case expires, ended
        // The iPhone app through TestFlight. `sent`: Apple has the build, and the desk cannot ask how
        // its check ended.
        case archiving, ready, sending, appleChecks, inTestFlight, sent, appStore, noAnswer, refused, noKey, badKey, agreement, signing
        /// The upload key does not open without a person, for example while this Mac is locked.
        case keyClosed
        /// phone-delivery.json cannot be read.
        case badDelivery
    }

    /// Why the desk cannot find a newer release now.
    enum Trouble: String, Codable {
        /// The list of trusted signers is missing.
        case noSigners
        /// This Mac was not installed from a release.
        case unavailable
        /// The newest commit is not signed by a key that the owner trusts.
        case refused
        /// The history of the branch was rewritten.
        case rewritten
        /// The check itself did not work.
        case checkFailed
    }

    /// A release that the desk has verified.
    struct Target: Codable, Equatable {
        var commit: String
        /// For example "1.4.0".
        var release: String
    }

    /// A signed iPhone app that waits for the iPhone.
    struct Build: Codable, Equatable {
        var commit: String
        var path: String
        /// When its provisioning profile was made, and when it ends.
        var profileMade: Date?
        var profileEnds: Date?
        /// For TestFlight: the release, the .ipa in place of the app, its build number, its hash, and when it was built.
        var release: String?
        var ipa: String?
        var number: String?
        var sha256: String?
        var built: Date?
    }

    /// A build that went to TestFlight, or whose upload started.
    struct Upload: Codable, Equatable {
        var commit: String
        var release: String
        var number: String
        var sha256: String
        var started: Date
        /// An earlier upload of the same file started, and its end is not known.
        var again = false
        /// Apple has the file.
        var sent: Date?
        /// The version that the iPhone had when Apple got the file. A rebuild of the same release has the
        /// same text, so this version alone does not say that the iPhone has the build.
        var over: String?
        /// Apple's ID of the upload.
        var id: String?
        /// Apple's check ended well, or nobody can ask any more.
        var ready: Date?
        /// Nobody could ask how Apple's check ended.
        var unknown: Bool?
        /// When the build stops working.
        var ends: Date?
    }

    /// One row, and the memory of its update. rollout.json holds it.
    struct Part: Codable, Equatable, Identifiable {
        /// The relay's rk, "desk", or "iphone".
        var id: String
        var name: String
        var kind: Kind
        /// `ReleaseVersion.text`. Empty: not known.
        var version = ""
        var state = State.waiting
        /// What happens now, or why not.
        var detail = ""
        var reason: Reason?
        /// The one next step for a person.
        var next: String?
        /// The next automatic try.
        var nextTry: Date?

        /// When the try that runs now started.
        var since: Date?
        /// When the desk asked the relay, or when an install on this Mac ended and its answer is due.
        var asked: Date?
        /// Since when a step on this Mac is put off, for example by an open approval card.
        var held: Date?
        /// What the relay's updater said before the desk asked, or when its time ended. The same text
        /// later is no news.
        var before: String?
        /// Since when the part answers with the target.
        var good: Date?
        var failures = 0
        /// No automatic try for this target any more.
        var stopped = false
        /// The owner chose Retry.
        var forced = false

        /// iPhone only.
        var build: Build?
        var profileEnds: Date?
        var renewAt: Date?
        var renewTried: Date?
        /// The name of the iPhone on the relays. Another iPhone or iPad does not change the row.
        var device: String?
        /// The commit that the desk installed last, and when. The relays know it only after the new
        /// app calls them.
        var installedCommit: String?
        var installed: Date?
        /// The newest build number that this desk made for TestFlight.
        var number: String?
        var upload: Upload?
        /// The owner chose to send the kept build. Only the next step takes it.
        var send: Bool?
        /// When the app on the iPhone from TestFlight ends, and when this Mac can sign no new one.
        var appEnds: Date?
        var signingEnds: Date?

        /// When it got another version, and when the last try failed. For the screens only.
        var updated: Date?
        var failed: Date?

        /// The name for `agent-sign-desk update retry <part>`.
        var handle: String { kind.isRelay ? name : id }

        /// The same part for another target. What is on the iPhone does not change with it.
        func reset() -> Part {
            var p = Part(id: id, name: name, kind: kind, version: version)
            (p.build, p.profileEnds, p.renewAt, p.renewTried) = (build, profileEnds, renewAt, renewTried)
            (p.device, p.installedCommit, p.installed, p.number) = (device, installedCommit, installed, number)
            (p.appEnds, p.signingEnds, p.updated) = (appEnds, signingEnds, updated)
            // What Apple has goes on.
            p.upload = upload?.sent == nil ? nil : upload
            return p
        }

        /// The step that runs, and how many there are. nil: none runs.
        var step: (number: Int, of: Int)? {
            let steps: [Reason]
            switch kind {
            case .relay, .macRelay: steps = [.checking, .building, .installing, .testing]
            case .desk: steps = [.unpacking, .building, .installing]
            case .phone: steps = PhoneDelivery.steps.contains { $0 == reason } ? PhoneDelivery.steps : [.building, .installing, .checkingVersion]
            }
            return steps.firstIndex { $0 == reason }.map { ($0 + 1, steps.count) }
        }
    }

    struct Rollout: Codable, Equatable {
        var target: Target?
        /// The owner started this update, so it goes on with automatic updates off.
        var owner = false
        var parts: [Part] = []
        /// Why the desk cannot find a newer release now, for the details and for the screens.
        var problem: String?
        var trouble: Trouble?
    }

    enum Standing: Equatable {
        /// The target, a newer commit, or nothing changed that the part is built from.
        case current
        case behind
        /// A development build, or a commit that is not in the desk's clone.
        case unknown
    }

    enum Answer: Equatable {
        /// Not asked yet in this process.
        case none
        /// It gave its status.
        case yes
        /// No route answered, or only something in front of the relay did.
        case away
        /// The relay itself answered with an error.
        case error(String)
    }

    /// A relay in the desk's store.
    struct Paired: Equatable {
        /// The relay's rk.
        var id: String
        var name: String
        /// The desk reaches it at a loopback address, so it runs on this Mac.
        var local: Bool
    }

    /// What the desk sees of one part now.
    struct Seen {
        var id: String
        var name: String
        var kind: Kind
        var version = ""
        var standing = Standing.unknown
        var answer = Answer.yes
        /// The relay's updater.
        var update: RelayStatus.Update?
        /// The relay runs a commit that the desk's clone does not have, and the desk looks for it now.
        var looking = false
        /// iPhone only: its name on the relays, and what the app says about itself.
        var device: String?
        var channel: String?
        var build: String?
        var ends: Date?
        /// How the newest upload stands to the target.
        var uploaded = Standing.unknown
        /// When the first of the certificate and the profiles for TestFlight ends.
        var signingEnds: Date?
        /// Desk only: this target crashed at launch, and the desk rolled it back.
        var crashed = false
    }

    enum Action: Equatable {
        case ask(String)
        case installMacRelay(String)
        case installDesk
        case buildPhone
        case installPhone(Build)
        case archivePhone
        case uploadPhone(Build)
        case askApple(Upload)

        var part: String {
            switch self {
            case .ask(let id), .installMacRelay(let id): return id
            case .installDesk: return deskID
            case .buildPhone, .installPhone, .archivePhone, .uploadPhone, .askApple: return phoneID
            }
        }
    }

    enum Outcome: Equatable {
        case done
        case built(Build)
        /// Not now. The desk tries again by itself.
        case waiting(String, Reason = .request)
        case needsYou(String, next: String, Reason)
        case failed(String, next: String?, Reason = .failed)
        /// Another try gives the same result, or needs a person first. Only the owner starts one.
        case stopped(State, String, next: String, Reason)
        /// Apple has the file. The ID of the upload, when the script gave one.
        case sent(String?)
        /// Apple already has this build number.
        case taken
        /// Apple still checks the build.
        case processing
        /// The build is in TestFlight. When it ends, if Apple said so.
        case inTestFlight(Date?)
        /// Nobody can ask Apple about the build any more.
        case cannotAsk
    }

    static let deskID = "desk", phoneID = "iphone"
    /// How long a relay must answer with the target before its update counts as done.
    static let settleTime: TimeInterval = 60
    static let relayTimeout: TimeInterval = 45 * 60
    /// How long a step that is put off on this Mac holds up the parts after it.
    static let holdTime: TimeInterval = 45 * 60
    /// How long the relay's updater may take to start and to find the release.
    static let staleTime: TimeInterval = 120
    /// A relay starts its updater at most once in 10 minutes. After this time the desk asks again.
    static let askAgain: TimeInterval = 11 * 60
    /// How long a new version on this Mac may take to answer.
    static let answerTime: TimeInterval = 5 * 60
    /// The time between looks at something that a person must change, such as the iPhone's cable.
    static let lookAgain: TimeInterval = 5 * 60
    static let profileWarning: TimeInterval = 14 * 86400
    static let signingWarning: TimeInterval = 30 * 86400
    static let day: TimeInterval = 86400
    static let minBattery = 30
    /// The error of a relay that cannot read what its updater wrote. Its mode is then "off", also
    /// when updates are on (badUpdateState in relay/internal/server/update.go).
    static let unreadable = "cannot read the state of the updater"

    /// What each part is built from. Each relay also pins the keys in allowed_signers, and so does
    /// the desk: a release that only changes the keys must reach them. version.sh gives every build
    /// its version.
    static func paths(_ k: Kind) -> [String] {
        switch k {
        case .relay, .macRelay: return ["relay", "allowed_signers"]
        case .desk: return ["app/AgentSignCore/Sources", "app/AgentSignCore/Package.swift", "app/desk", "install.sh", "allowed_signers",
                             "relay/deploy/version.sh"]
        case .phone:
            return ["app/App", "app/Content", "app/Service", "app/AgentSignCore/Sources/AgentSignCore", "app/AgentSignCore/Package.swift",
                    "app/project.yml", "app/build.sh", "app/check-app.sh", "relay/deploy/version.sh"]
        }
    }

    // MARK: One step

    /// Takes what the desk sees, updates every part, and returns what to start now. `running`: the
    /// parts whose action runs in this process. `checked` false: this process has not checked the
    /// branch, or the last check refused it, so nothing starts on this Mac. Any step can run twice
    /// without harm.
    static func step(_ r: inout Rollout, target: Target?, seen: [Seen], automatic: Bool, checked: Bool = true, delivery: PhoneDelivery = .init(),
                     running: Set<String>, now: Date) -> [Action] {
        take(target, &r)
        r.parts = seen.map { s in
            var p = r.parts.first { $0.id == s.id } ?? Part(id: s.id, name: s.name, kind: s.kind)
            (p.name, p.kind) = (s.name, s.kind)
            if !s.version.isEmpty, s.version != p.version {
                if !p.version.isEmpty { p.updated = now }
                p.version = s.version
            }
            p.device = s.device ?? p.device
            return p
        }
        guard let t = r.target else {
            for i in r.parts.indices { say(&r.parts[i], .waiting, .noRelease, "No checked release to compare with yet") }
            return []
        }
        var actions: [Action] = []
        let relays = seen.indices.filter { seen[$0].kind.isRelay }
        for kind in [Kind.relay, .macRelay, .desk, .phone] {
            for i in seen.indices where seen[i].kind == kind {
                let s = seen[i]
                let may = automatic || r.owner || r.parts[i].forced
                if kind == .relay {
                    if let a = relay(&r.parts[i], s, t, may: may, now: now) { actions.append(a) }
                    continue
                }
                // One at a time on this Mac: a restart of the desk stops a build that runs.
                let busy = seen.contains { !($0.kind == .relay) && running.contains($0.id) } || actions.contains { if case .ask = $0 { false } else { true } }
                let before = r.parts.indices.filter { order(seen[$0].kind) < order(kind) }
                var hold: (Reason, String)?
                if !checked {
                    hold = (.unchecked, "Waits for a good check of the release")
                } else if before.contains(where: { unsettled(r.parts[$0], seen[$0], now) }) {
                    hold = (.queued, kind == .phone && !before.contains { seen[$0].kind.isRelay && unsettled(r.parts[$0], seen[$0], now) }
                        ? "Waits for Agent Sign Desk" : "Waits for the relays")
                } else if !kind.isRelay, !relays.isEmpty, !relays.contains(where: { seen[$0].answer == .yes }) {
                    hold = (.noRelay, "No relay answers, so the update stops here")
                } else if busy {
                    hold = (.queued, "Waits for another step on this Mac")
                }
                let runs = running.contains(s.id)
                // The click counts now or never: a prompt must not open by itself later.
                let send = r.parts[i].send == true
                r.parts[i].send = nil
                if kind == .phone, !delivery.readable {
                    if !runs { say(&r.parts[i], .needsYou, .badDelivery, PhoneDelivery.unreadable, next: PhoneDelivery.correct) }
                    continue
                }
                let a = kind == .phone && delivery.channel == .testflight
                    ? testFlight(&r.parts[i], s, t, delivery, may: may, send: send, hold: hold, running: runs, now: now)
                    : local(&r.parts[i], s, t, may: may, hold: hold, running: runs, now: now)
                if let a { actions.append(a) }
            }
        }
        if counted(r).allSatisfy({ $0.state == .current }) { r.owner = false }
        return actions
    }

    private static func order(_ k: Kind) -> Int { [.relay: 0, .macRelay: 1, .desk: 2, .phone: 3][k]! }

    /// True while the parts after this one wait for it. A part that failed, is away, or needs a
    /// person does not hold up the others. So a Linux relay holds them up only in its first try.
    private static func unsettled(_ p: Part, _ s: Seen, _ now: Date) -> Bool {
        if s.answer == .none { return true }
        if p.since != nil { return p.kind != .relay || p.failures == 0 }
        return p.held.map { abs(now.timeIntervalSince($0)) < holdTime } ?? false
    }

    /// Starts an update to `target`, when it is another one.
    static func take(_ target: Target?, _ r: inout Rollout) {
        guard let target, target != r.target else { return }
        // The owner's "Update everything" covers a release that arrives while the update runs.
        r.owner = r.owner && r.parts.contains { $0.since != nil }
        r.target = target
        r.parts = r.parts.map { $0.reset() }
    }

    /// A Linux relay. It fetches, checks, and installs the release itself. The desk only asks.
    private static func relay(_ p: inout Part, _ s: Seen, _ t: Target, may: Bool, now: Date) -> Action? {
        if s.answer == .none { return nil }
        let late = p.since.map { now.timeIntervalSince($0) > relayTimeout } ?? false
        if s.answer != .yes {
            p.good = nil
            if late {
                fail(&p, "\(p.name) did not come back in 45 minutes", next: "Look at \(p.name): sudo systemctl status agent-sign", .timeout, now: now)
            } else if p.since != nil {
                say(&p, .updating, .testing, "Waits for \(p.name) to answer again")
            } else if s.standing == .current {
                say(&p, .current, .away, "Cannot reach it now")
            } else if p.state == .failed {
                // The reason of the last try says more.
            } else if case .error(let why) = s.answer {
                say(&p, .needsYou, .error, "\(p.name) answered with an error: \(clean(why))", next: "Look at \(p.name), or pair this Mac with it again")
            } else {
                say(&p, .waiting, .away, "Cannot reach \(p.name)", next: "Start \(p.name), or connect this Mac to its network")
            }
            return nil
        }
        if s.standing == .current {
            settle(&p, now: now)
            return nil
        }
        p.good = nil
        let u = s.update ?? RelayStatus.Update.none
        switch u.mode {
        case "on": break
        case "local":
            p.since = nil
            say(&p, .waiting, .local, "The desk on that Mac updates it",
                next: "If \(p.name) is on this Mac, run: agent-sign-desk local \(p.name) http://127.0.0.1:7443")
            return nil
        default:
            p.since = nil
            if u.error?.contains(unreadable) == true {
                // Updates can be on there. A check writes the state again.
                say(&p, .needsYou, .unreadable, "\(p.name) cannot read the state of its updater", next: "On \(p.name), run: sudo agent-sign-update now")
                return nil
            }
            // Only root on the server can turn updates on.
            say(&p, .needsYou, .off, "Updates are off on \(p.name)", next: "On \(p.name), run: sudo agent-sign-update enable \(t.commit)")
            return nil
        }
        func ask() -> Action {
            // Its own work before the question does not count.
            (p.since, p.asked, p.before) = (p.asked == nil ? now : p.since ?? now, now, news(u))
            (p.forced, p.stopped, p.nextTry) = (false, false, nil)
            say(&p, .updating, .asked, "Asked to check for the update")
            return .ask(p.id)
        }
        if p.forced { return ask() }
        let final = u.state == "failed" && u.target == t.commit && isFinal(u.error ?? "", t)
        // The updater does not skip or refuse the release any more, for example after an `enable` on the
        // server. A check says nothing yet: the updater also looks at a release that it skips.
        if p.stopped, !final, u.state != "checking" { (p.stopped, p.failures, p.nextTry, p.state) = (false, 0, nil, .waiting) }
        let asked = p.asked.map { now.timeIntervalSince($0) } ?? .infinity
        // The relay's answer can be older than the question.
        let old = p.since != nil && news(u) == p.before
        // A wait with a text is the end of a check: the relay was busy all the time.
        let busy = u.state == "waiting" && reason(u, t) != nil
        if ["checking", "building", "waiting", "installing"].contains(u.state), !busy {
            // The same work as when its time ended stays failed.
            if p.stopped || (p.since == nil && p.state == .failed && p.before == news(u)) { return nil }
            p.since = p.since ?? now
            if late {
                p.before = news(u)
                fail(&p, u.state == "waiting" ? "A request stayed open on \(p.name) for 45 minutes" : "\(p.name) did not finish in 45 minutes",
                     next: "Look at \(p.name): sudo agent-sign-update status", .timeout, now: now)
            } else if u.state == "waiting" {
                say(&p, .waiting, .request, "\(p.name) installs it when no request is open")
            } else {
                let what: Reason = u.state == "installing" ? .installing : u.state == "building" ? .building : .checking
                say(&p, .updating, what, progress(what))
            }
            return nil
        }
        if s.looking, !p.stopped {
            // Possibly a release that this desk does not know yet, so the relay is not behind.
            (p.since, p.asked, p.nextTry) = (nil, nil, nil)
            say(&p, .waiting, .unchecked, "Checking for a newer release")
            return nil
        }
        if u.state == "failed", !old, final || p.since != nil {
            if p.stopped { return nil }
            p.stopped = final
            let why = reason(u, t)
            // The words of the updater after a rollback. They only choose the words of a screen.
            let back = u.error?.contains("did not stay up") == true
            fail(&p, final ? "\(p.name) did not keep the update: \(why ?? "")" : why.map { "The update on \(p.name) failed: \($0)" } ?? "The check on \(p.name) failed",
                 next: final ? "To allow it again, run on \(p.name): sudo agent-sign-update enable \(t.commit)" : nil, back ? .wentBack : .failed, now: now)
            return nil
        }
        if busy, !old, p.since != nil {
            fail(&p, "\(p.name) was busy with requests, so it did not install the update", next: nil, .timeout, now: now)
            return nil
        }
        if p.since != nil, p.asked != nil {
            if late {
                fail(&p, "\(p.name) did not start the update in 45 minutes", next: "On \(p.name), run: sudo agent-sign-update status", .timeout, now: now)
            } else if old, asked < askAgain {
                // It has not checked yet.
            } else if old {
                return ask()
            } else if asked >= staleTime {
                fail(&p, u.state == "not_release" ? "The newest source that \(p.name) sees is not a release"
                    : "\(p.name) found no newer release", next: nil, .notYet, now: now)
            }
            return nil
        }
        if p.stopped || !due(p, now) { return nil }
        guard may else {
            p.since = nil
            offer(&p, t)
            return nil
        }
        return ask()
    }

    /// A part that this Mac builds and installs: its own relay, the desk, and the iPhone app.
    private static func local(_ p: inout Part, _ s: Seen, _ t: Target, may: Bool, hold: (Reason, String)?, running: Bool, now: Date) -> Action? {
        let renew = p.kind == .phone && s.standing == .current && (renewDue(p, now) || (p.forced && p.installedCommit == t.commit))
        if s.standing == .current, !renew, !running {
            if p.kind == .macRelay, s.answer != .yes {
                p.good = nil
                if s.answer == .none { return nil }
                if let a = p.since, now.timeIntervalSince(a) <= relayTimeout { say(&p, .updating, .testing, "Waits for \(p.name) to answer again") } else {
                    p.since = nil
                    say(&p, .current, .away, "Cannot reach it now")
                }
                return nil
            }
            if p.kind == .macRelay { settle(&p, now: now) } else { finish(&p) }
            if p.kind == .phone, let ends = p.profileEnds, ends.timeIntervalSince(now) < profileWarning {
                say(&p, .current, ends > now ? .expires : .ended, stops(ends, now))
            }
            return nil
        }
        // A script of an earlier desk can still install the relay, so its first answer counts first.
        if running || s.answer == .none { return nil }
        if p.stopped && !p.forced && !s.crashed { return nil }
        if p.kind == .macRelay, s.answer != .yes, p.since == nil {
            say(&p, .waiting, .away, "Cannot reach \(p.name)", next: "Start the relay on this Mac")
            return nil
        }
        if let started = p.since {
            if let a = p.asked {
                // Installed. It must answer with the new version now.
                if now.timeIntervalSince(a) > answerTime {
                    p.stopped = p.kind == .macRelay
                    fail(&p, p.kind == .desk ? "Agent Sign Desk did not restart" : "\(p.name) does not answer with the new version",
                         next: p.kind == .desk ? "Quit and open Agent Sign Desk" : "Look at ~/Library/Logs/agent-sign.log",
                         p.kind == .desk ? .restart : .away, now: now)
                }
                return nil
            }
            interrupted(&p, started, now)
        }
        if s.crashed, !p.forced {
            (p.stopped, p.nextTry, p.failed) = (true, nil, now)
            say(&p, .failed, .wentBack, "This version crashed at launch, so the desk put the old one back", next: "Wait for the next release, or choose Try again")
            return nil
        }
        guard may else {
            if renew, let ends = p.profileEnds {
                say(&p, .needsYou, ends > now ? .expires : .ended, stops(ends, now), next: everything)
            } else {
                offer(&p, t)
            }
            return nil
        }
        // Never over a build that this Mac's owner made by hand, without a word.
        if s.standing == .unknown, p.kind != .desk, !p.forced {
            say(&p, .needsYou, p.version.isEmpty ? .unknown : .ownBuild, p.version.isEmpty ? "The version of \(p.name) is not known" : "\(p.name) has a development build",
                next: "To replace it with \(t.release), choose Try again")
            return nil
        }
        guard due(p, now) else { return nil }
        if let hold {
            say(&p, .waiting, hold.0, hold.1)
            return nil
        }
        p.since = now
        p.nextTry = nil
        switch p.kind {
        case .relay, .macRelay: return .installMacRelay(p.id)
        case .desk: return .installDesk
        case .phone:
            if let b = p.build, b.commit == t.commit, b.ipa == nil, b.profileEnds.map({ $0 > now }) ?? true { return .installPhone(b) }
            p.build = nil
            return .buildPhone
        }
    }

    /// The iPhone app through TestFlight: build it, send it, wait for Apple, and wait for the iPhone.
    /// iOS installs it, so the desk never touches the iPhone here.
    private static func testFlight(_ p: inout Part, _ s: Seen, _ t: Target, _ d: PhoneDelivery, may: Bool, send: Bool, hold: (Reason, String)?, running: Bool, now: Date) -> Action? {
        if running { return nil }
        if let started = p.since { interrupted(&p, started, now) }
        func soon(_ e: Date?) -> Bool { e.map { $0.timeIntervalSince(now) < profileWarning } ?? false }
        let up = p.upload.flatMap { $0.sent == nil ? nil : $0 }
        // The iPhone has the newest build, or the target from TestFlight in a copy that still works
        // for a while. An app from Xcode does not count: the owner chose another channel.
        // After a rebuild, an older relay still reports the version from before it: that says nothing.
        let says = p.version != up?.over || s.ends != nil || s.channel == "appstore"
        let there = (up != nil && s.build == up?.number) || (s.standing == .current && s.channel != "xcode" && !soon(s.ends) && says)
        if let up, let sent = up.sent, up.ready == nil, !there {
            if p.stopped && !p.forced || !due(p, now) { return nil }
            p.nextTry = now.addingTimeInterval(now.timeIntervalSince(sent) < 2 * 3600 ? 60 : 600)
            return .askApple(up)
        }
        // The App Store has no end date.
        let ends = s.channel == "appstore" ? nil : up?.ends ?? s.ends
        (p.appEnds, p.signingEnds) = (ends, s.signingEnds)
        let renew = ((s.standing == .current && s.channel != "xcode") || s.uploaded == .current) && soon(ends)
        if !renew, there {
            finish(&p)
            if let e = s.signingEnds, e.timeIntervalSince(now) < signingWarning {
                say(&p, .current, .signing, "The certificate or a profile for TestFlight ends on \(date(e))")
            }
            return nil
        }
        if !renew, up?.ready != nil, s.uploaded == .current, p.forced {
            // The owner chose Retry: Apple can have refused the build later, or it is not there any more.
            p.upload = nil
        } else if !renew, let up, up.ready != nil, s.uploaded == .current {
            finish(&p)
            if s.channel == "appstore" {
                say(&p, .waiting, .appStore, "\(up.release) is in TestFlight. The App Store has \(label(p.version))", next: "To put it in the App Store, submit it in App Store Connect")
            } else {
                let late = up.ready.map { now.timeIntervalSince($0) > day } ?? false
                if up.unknown == true {
                    say(&p, .waiting, .sent, late ? "The iPhone does not have \(up.release) yet" : "\(up.release) was sent to Apple",
                        next: "When TestFlight shows it, tap Update, and open Agent Sign once. If Apple refused it, choose Try again")
                    return nil
                }
                say(&p, .waiting, .inTestFlight, late ? "The iPhone does not have \(up.release) yet" : "\(up.release) is in TestFlight",
                    next: late ? "Open TestFlight on your iPhone and tap Update. Then open Agent Sign once" : "Open TestFlight on your iPhone and tap Update")
            }
            return nil
        }
        if p.stopped && !p.forced { return nil }
        guard may || send else {
            if renew, let ends { say(&p, .needsYou, ends > now ? .expires : .ended, stops(ends, now), next: everything) } else { offer(&p, t) }
            return nil
        }
        guard due(p, now) || send else { return nil }
        if let hold {
            say(&p, .waiting, hold.0, hold.1)
            return nil
        }
        if let b = p.build, b.commit == t.commit, b.ipa != nil {
            if d.upload == .off, case .needsYou(let why, let next, let reason) = PhoneDelivery.noKey {
                say(&p, .needsYou, reason, why, next: next)
                return nil
            }
            guard d.auto || send else {
                let what = "Version \(t.release), build \(b.number ?? ""), is ready. After you send it, iOS picks the time of the install, also while a request is open"
                if renew, let ends {
                    say(&p, .needsYou, ends > now ? .expires : .ended, "\(stops(ends, now)). \(what)", next: sendIt)
                } else {
                    say(&p, .needsYou, .ready, what, next: sendIt)
                }
                return nil
            }
            (p.since, p.nextTry) = (now, nil)
            return .uploadPhone(b)
        }
        (p.since, p.nextTry, p.build) = (now, nil, nil)
        return .archivePhone
    }

    /// The desk stopped in the middle of a step. The first time, start again at once.
    private static func interrupted(_ p: inout Part, _ started: Date, _ now: Date) {
        p.since = nil
        p.failures += 1
        p.nextTry = p.failures > 1 ? now.addingTimeInterval(UpdateLogic.retryDelay(failures: p.failures - 1)) : nil
        if p.failures > 1 { say(&p, .failed, .interrupted, "The desk stopped during this step, \(p.failures) times since \(date(started))") }
    }

    // MARK: The end of an action

    /// Takes the result of an action. A result for an older target only ends the try.
    static func apply(_ o: Outcome, of a: Action, for t: Target, to r: inout Rollout, now: Date) {
        guard let i = r.parts.firstIndex(where: { $0.id == a.part }) else { return }
        // What Apple has counts, also when a newer release came meanwhile.
        if case .uploadPhone(let b) = a {
            var o = o
            if o == .taken, r.parts[i].upload?.again == true { o = .sent(nil) }
            if case .sent(let id) = o { return sent(b, id, &r.parts[i], now) }
        }
        guard r.target == t else {
            if case .done = o, a.part == deskID { return }
            r.parts[i].since = nil
            return
        }
        var p = r.parts[i]
        defer { r.parts[i] = p }
        if case .ask = a {
            // The relay's own status says how it goes on, also when only the answer was lost.
            if case .done = o { return }
            if case .waiting(let why, _) = o { return say(&p, .updating, .asked, why) }
        }
        if case .installPhone(let b) = a, case .done = o {
            // The profile of the new app counts from now on.
            (p.renewTried, p.installed, p.updated) = (now, now, now)
            p.profileEnds = b.profileEnds
            p.renewAt = b.profileEnds.map { ends in
                // A profile of a free account lasts 7 days only.
                ends.addingTimeInterval(-min(profileWarning, ends.timeIntervalSince(b.profileMade ?? .distantPast) / 2))
            }
            p.build = nil
            p.version = "\(t.release)+\(t.commit)"
            p.installedCommit = t.commit
            finish(&p)
            return
        }
        if case .askApple(let u) = a, u.commit != t.commit {
            // An older build that Apple refuses, or does not finish, makes room for the target.
            var ended = o == .processing && u.sent.map { now.timeIntervalSince($0) > day } ?? false
            if case .stopped = o { ended = true }
            if ended {
                (p.upload, p.nextTry) = (nil, nil)
                return
            }
        }
        switch o {
        case .done:
            p.asked = now
            p.forced = false
            say(&p, .updating, p.kind == .desk ? .restarting : .testing, p.kind == .desk ? "Restarting" : "Waits for \(p.name) to answer")
        case .built(let b):
            p.since = nil
            p.failures = 0
            p.build = b
            p.number = b.number ?? p.number
            say(&p, .updating, b.ipa == nil ? .building : .archiving, "The app is built")
        case .waiting(let why, .noAnswer):
            // Apple is away. The same file goes again later.
            if case .uploadPhone = a {
                p.since = nil
                p.failures += 1
                p.nextTry = now.addingTimeInterval(UpdateLogic.retryDelay(failures: p.failures))
            }
            say(&p, .waiting, .noAnswer, why)
        case .waiting(let why, let reason):
            p.since = nil
            p.held = p.held ?? now
            p.nextTry = now.addingTimeInterval(lookAgain)
            say(&p, .waiting, reason, why)
        case .needsYou(let why, let next, let reason):
            (p.since, p.held) = (nil, nil)
            // The kept build waits for the owner's click, not for a new look.
            p.nextTry = reason == .ready ? nil : now.addingTimeInterval(lookAgain)
            say(&p, .needsYou, reason, why, next: next)
        case .failed(let why, let next, let reason):
            var reason = reason
            if case .installPhone = a, reason == .failed { reason = .notInstalled }
            fail(&p, clean(why), next: next, reason, now: now)
            // The kept app can be the cause.
            switch a {
            case .installPhone where p.failures > 1, .uploadPhone: p.build = nil
            default: break
            }
        case .stopped(let state, let why, let next, let reason):
            p.stopped = true
            fail(&p, clean(why), next: next, reason, now: now)
            p.state = state
            // Apple does not take this file: the next try builds another one.
            if reason == .refused { (p.build, p.upload) = (nil, nil) }
        case .taken:
            p.build = nil
            fail(&p, "Apple already has a build with this number", next: nil, .failed, now: now)
        case .processing:
            if let sent = p.upload?.sent, now.timeIntervalSince(sent) > day, p.forced {
                // The owner chose Retry, and Apple still has no end: the next step builds another one.
                (p.upload, p.nextTry) = (nil, nil)
                say(&p, .waiting, .queued, "Apple did not finish its check, so the desk builds the app again")
            } else if let sent = p.upload?.sent, now.timeIntervalSince(sent) > day {
                p.stopped = true
                fail(&p, "Apple did not finish its check in 24 hours", next: "Look at the build in App Store Connect. Then choose Try again", .timeout, now: now)
            } else {
                say(&p, .updating, .appleChecks, progress(.appleChecks))
            }
        case .inTestFlight(let ends):
            p.upload?.ready = now
            if let ends { p.upload?.ends = ends }
            (p.nextTry, p.stopped, p.forced) = (nil, false, false)
            say(&p, .updating, .inTestFlight, "In TestFlight")
        case .cannotAsk:
            p.upload?.ready = now
            p.upload?.unknown = true
            (p.nextTry, p.stopped, p.forced) = (nil, false, false)
            say(&p, .updating, .sent, "Sent to Apple")
        case .sent: break
        }
    }

    /// Apple has the file. Its 90 days start now, until Apple says another date.
    private static func sent(_ b: Build, _ id: String?, _ p: inout Part, _ now: Date) {
        p.upload = Upload(commit: b.commit, release: b.release ?? "", number: b.number ?? "", sha256: b.sha256 ?? "", started: p.upload?.started ?? now,
                          sent: now, over: p.version, id: id, ends: now.addingTimeInterval(PhoneDelivery.lifetime))
        (p.since, p.held, p.build, p.nextTry) = (nil, nil, nil, nil)
        (p.failures, p.stopped, p.forced) = (0, false, false)
        say(&p, .updating, .appleChecks, progress(.appleChecks))
    }

    /// A step of the action starts: the row says what runs now. The start of an upload is saved
    /// before it, so that a desk that stopped knows that Apple can have the file. False: a newer
    /// release took the place of this one, so the action must not send anything.
    @discardableResult
    static func began(_ a: Action, _ step: Reason, in r: inout Rollout, now: Date) -> Bool {
        guard let i = r.parts.firstIndex(where: { $0.id == a.part }), r.parts[i].since != nil else { return false }
        if case .uploadPhone(let b) = a {
            r.parts[i].upload = Upload(commit: b.commit, release: b.release ?? "", number: b.number ?? "", sha256: b.sha256 ?? "", started: now,
                                       again: r.parts[i].upload.map { $0.sent == nil && $0.sha256 == b.sha256 } ?? false)
        }
        say(&r.parts[i], .updating, step, progress(step))
        return true
    }

    private static func progress(_ step: Reason) -> String {
        switch step {
        case .checking: return "Checking the release"
        case .unpacking: return "Unpacking the release"
        case .building: return "Building. This takes minutes"
        case .installing: return "Installing"
        case .checkingVersion: return "Checking the version"
        case .archiving: return "Building the app for TestFlight. This takes minutes"
        case .sending: return "Sending the app to Apple"
        case .appleChecks: return "Apple checks the app"
        default: return "Working"
        }
    }

    // MARK: The owner

    /// "Update everything": goes on with automatic updates off, and tries failed parts again now. A
    /// part that went back, or that a person must look at first, starts only with its own Retry.
    static func updateAll(_ r: inout Rollout) {
        r.owner = true
        for i in r.parts.indices where r.parts[i].since == nil && !r.parts[i].stopped {
            if r.parts[i].state == .failed { retry(&r.parts[i]) }
            r.parts[i].nextTry = nil
        }
    }

    /// "Send to TestFlight": the owner is there for Touch ID. False: no build waits for it,
    /// or there is no key.
    static func sendPhone(_ r: inout Rollout, _ d: PhoneDelivery) -> Bool {
        guard d.channel == .testflight, d.upload != .off, let i = r.parts.firstIndex(where: { $0.id == phoneID }), r.parts[i].since == nil, r.parts[i].build?.ipa != nil else { return false }
        (r.parts[i].send, r.parts[i].stopped) = (true, false)
        return true
    }

    /// Retry of one part, by its name. False: no such part.
    static func retry(_ name: String, in r: inout Rollout) -> Bool {
        let n = name.lowercased()
        guard let i = r.parts.firstIndex(where: { $0.id == n }) ?? r.parts.firstIndex(where: { $0.name.lowercased() == n }) else { return false }
        if r.parts[i].since == nil { retry(&r.parts[i]) }
        return true
    }

    private static func retry(_ p: inout Part) {
        (p.forced, p.stopped, p.failures, p.nextTry, p.renewTried) = (true, false, 0, nil, nil)
    }

    /// The Mac slept: that time does not count for a step that runs.
    static func slept(_ time: TimeInterval, _ r: inout Rollout) {
        for i in r.parts.indices {
            r.parts[i].since? += time
            r.parts[i].asked? += time
            r.parts[i].held? += time
            r.parts[i].good = nil
        }
    }

    // MARK: Helpers

    private static let everything = "Choose Update everything"
    static let sendIt = "To send it to TestFlight, run: agent-sign-desk phone upload"

    private static func say(_ p: inout Part, _ s: State, _ reason: Reason?, _ detail: String, next: String? = nil) {
        (p.state, p.reason, p.detail, p.next) = (s, reason, detail, next)
    }

    private static func stops(_ ends: Date, _ now: Date) -> String {
        "The app on the iPhone \(ends > now ? "stops" : "stopped") working on \(date(ends))"
    }

    /// The parts that this Mac updates.
    private static func counted(_ r: Rollout) -> [Part] { r.parts.filter { $0.reason != .notChosen } }

    /// Nothing starts by itself. After a failure, its reason stays.
    private static func offer(_ p: inout Part, _ t: Target) {
        p.nextTry = nil
        if p.state != .failed { say(&p, .needsYou, .behind, "\(t.release) is available", next: everything) }
        p.next = p.next ?? everything
    }

    private static func fail(_ p: inout Part, _ why: String, next: String?, _ reason: Reason, now: Date) {
        p.failures += 1
        (p.since, p.asked, p.held, p.good, p.forced, p.failed) = (nil, nil, nil, nil, false, now)
        p.nextTry = p.stopped ? nil : now.addingTimeInterval(UpdateLogic.retryDelay(failures: p.failures))
        say(&p, .failed, reason, why, next: next)
    }

    private static func finish(_ p: inout Part) {
        (p.since, p.asked, p.held, p.before, p.good, p.nextTry) = (nil, nil, nil, nil, nil, nil)
        (p.failures, p.stopped, p.forced) = (0, false, false)
        say(&p, .current, nil, "")
    }

    /// The part reports the target. After an update, it must do so for a while.
    private static func settle(_ p: inout Part, now: Date) {
        guard p.since != nil else { return finish(&p) }
        let good = p.good ?? now
        p.good = good
        if now.timeIntervalSince(good) >= settleTime { return finish(&p) }
        say(&p, .updating, .testing, "Installed. Checking that it stays up")
    }

    /// A time far in the future comes from a clock that was wrong.
    private static func due(_ p: Part, _ now: Date) -> Bool {
        guard let n = p.nextTry else { return true }
        return now >= n || n.timeIntervalSince(now) > UpdateLogic.maxRetryInterval
    }

    /// At most one try each day: Xcode can put the same profile in the new app.
    private static func renewDue(_ p: Part, _ now: Date) -> Bool {
        guard let at = p.renewAt, now >= at else { return false }
        return p.since != nil || p.build != nil || p.failures > 0 || p.forced || p.renewTried.map { abs(now.timeIntervalSince($0)) > day } ?? true
    }

    private static func news(_ u: RelayStatus.Update) -> String { "\(u.state) \(u.target ?? "") \(u.checked ?? 0)" }

    /// True for a failure that the updater gives again at each check, until root on the server or a
    /// newer release changes it: it skips the release, or it refuses it. The words are in
    /// relay/deploy/agent-sign-update. It tries again by itself after any other failure.
    private static func isFinal(_ error: String, _ t: Target) -> Bool {
        error.contains("\(t.commit) is skipped until a newer release") || error.hasPrefix("skip \(t.commit): ") || error.hasPrefix("refuse \(t.commit): ")
    }

    /// The updater's text for a row: the release and short commits in place of full ones. The desk
    /// says itself when it tries again.
    private static func reason(_ u: RelayStatus.Update, _ t: Target) -> String? {
        let s = clean((u.error ?? "").replacingOccurrences(of: t.commit, with: t.release)
            .replacingOccurrences(of: "([0-9a-f]{7})[0-9a-f]{33}", with: "$1", options: .regularExpression)
            .replacingOccurrences(of: "The next check tries again.", with: "")).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return s.isEmpty ? nil : s
    }

    /// One short line of plain text from another part.
    static func clean(_ s: String) -> String {
        let line = s.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        return String(String.UnicodeScalarView(line.unicodeScalars.filter { $0.value >= 0x20 && $0.properties.generalCategory != .control && $0.properties.generalCategory != .format }).prefix(200))
    }

    private static func date(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "d MMMM"
        return f.string(from: d)
    }

    /// The release of a version text, or its short commit when it has no release number.
    static func label(_ version: String) -> String {
        guard let v = ReleaseVersion(version) else { return version.isEmpty ? "unknown" : version }
        if !["0.0.0", "dev"].contains(v.release) { return v.commit == nil ? "\(v.release) (development)" : v.release }
        return v.commit.map(UpdateLogic.short) ?? "development"
    }

    /// The one line for the whole system, in the words of the window.
    static func overall(_ r: Rollout, automatic: Bool, delivery: PhoneDelivery = .init(), done: UpdateDone? = nil, now: Date = Date()) -> FleetText.Line {
        FleetText.line(FleetSnapshot(r, automatic: automatic, delivery: delivery, done: done), ListTime(now: now, locale: .current, timeZone: .current))
    }

    /// The state of a part in words.
    static func words(_ p: Part) -> String {
        (p.state == .needsYou ? "needs you" : p.state == .current ? "up to date" : p.state.rawValue)
            + (p.detail.isEmpty ? "" : ": \(p.detail)") + (p.next.map { ". \($0)" } ?? "")
    }

    /// The text of `agent-sign-desk update`.
    static func report(_ r: Rollout, automatic: Bool, delivery: PhoneDelivery = .init(), done: UpdateDone? = nil, now: Date = Date()) -> String {
        func again(_ p: Part) -> String {
            guard p.state == .failed, automatic || r.owner, let n = p.nextTry, n > now else { return "" }
            return ". The next try is at \(DeskState.timeFormat.string(from: n))"
        }
        let handles = r.parts.map(\.handle), versions = r.parts.map { label($0.version) }
        func pad(_ s: String, _ all: [String]) -> String { s.padding(toLength: all.map(\.count).max() ?? 0, withPad: " ", startingAt: 0) }
        let rows = r.parts.indices.map { "\(pad(handles[$0], handles))  \(pad(versions[$0], versions))  \(words(r.parts[$0]))\(again(r.parts[$0]))" }
        return ([overall(r, automatic: automatic, delivery: delivery, done: done, now: now).text] + rows).joined(separator: "\n")
    }

    // MARK: The iPhone

    /// What this Mac needs to build the iPhone app.
    struct PhoneSetup {
        var xcode = true
        var xcodegen = true
        /// The values of build.env. nil: no such file.
        var settings: [String: String]?
        var identity = true
        /// The charge in percent on battery. nil: on power.
        var battery: Int?
        /// The app goes to TestFlight, not to the iPhone.
        var testFlight = false
        var xcodeVersion = 0
        /// The desk holds an upload key.
        var key = true
    }

    static func blocked(_ s: PhoneSetup) -> Outcome? {
        if !s.xcode { return .needsYou("The iPhone app needs Xcode", next: "Install Xcode, open it one time, then run: sudo xcode-select -s /Applications/Xcode.app", .noXcode) }
        if s.testFlight, s.xcodeVersion < 26 { return .needsYou("TestFlight needs Xcode 26 or newer", next: "Update Xcode, and open it one time", .noXcode) }
        if !s.xcodegen { return .needsYou("The iPhone app needs XcodeGen", next: "Run: brew install xcodegen", .noXcodeGen) }
        guard let env = s.settings else {
            return .needsYou("There are no build settings for the iPhone app", next: "Copy app/build.env.example to ~/.config/agent-sign/build.env, and set your values", .noSettings)
        }
        for key in ["AGENT_SIGN_TEAM_ID", "AGENT_SIGN_BUNDLE_ID"] + (s.testFlight ? PhoneDelivery.settings : ["AGENT_SIGN_DEVICE"]) where (env[key] ?? "").isEmpty {
            return .needsYou("The build settings do not have \(key)", next: "Set \(key) in ~/.config/agent-sign/build.env",
                             key == "AGENT_SIGN_DEVICE" ? .notChosen : .noSettings)
        }
        if !s.identity {
            return s.testFlight ? .needsYou("This Mac has no Apple Distribution certificate", next: "In Xcode, open Settings, Accounts, Manage Certificates, and add one", .signing)
                : .needsYou("This Mac has no identity to sign the iPhone app", next: "Open Xcode, then Settings, then Accounts, and sign in", .noIdentity)
        }
        if s.testFlight, !s.key { return PhoneDelivery.noKey }
        if let b = s.battery, b < minBattery { return .waiting("The battery is at \(b)%. Connect this Mac to power", .battery) }
        return nil
    }

    /// The KEY=value lines of build.env, as app/build.sh reads them.
    static func settings(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            var v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            for q in ["\"", "'"] where v.count >= 2 && v.hasPrefix(q) && v.hasSuffix(q) { v = String(v.dropFirst().dropLast()) }
            out[line[..<eq].trimmingCharacters(in: .whitespaces)] = v
        }
        return out
    }

    /// The charge from `pmset -g batt`, when the Mac runs on its battery.
    static func battery(_ pmset: String) -> Int? {
        guard pmset.contains("'Battery Power'"), let end = pmset.firstIndex(of: "%") else { return nil }
        return Int(String(pmset[..<end].reversed().prefix { $0.isNumber }.reversed()))
    }

    static let phoneAway = "Connect or unlock your iPhone"

    /// The iPhone in the output of `devicectl list devices --json-output`. nil: it can take the app.
    static func phoneBlock(_ json: Data, device: String) -> Outcome? {
        struct List: Decodable {
            struct Device: Decodable {
                struct Hardware: Decodable { var udid: String? }
                struct Properties: Decodable { var developerModeStatus: String? }
                struct Connection: Decodable { var tunnelState: String?; var pairingState: String? }
                var identifier: String?
                var hardwareProperties: Hardware?
                var deviceProperties: Properties?
                var connectionProperties: Connection?
            }
            struct Result: Decodable { var devices: [Device] }
            var result: Result
        }
        let id = device.lowercased()
        guard let list = try? JSONDecoder().decode(List.self, from: json),
              let d = list.result.devices.first(where: { $0.identifier?.lowercased() == id || $0.hardwareProperties?.udid?.lowercased() == id }),
              d.connectionProperties?.tunnelState != "unavailable" else { return .waiting(phoneAway, .away) }
        if d.connectionProperties?.pairingState == "unpaired" {
            return .needsYou("The iPhone does not trust this Mac", next: "Connect the iPhone with a cable, and tap Trust on it", .notTrusted)
        }
        if d.deviceProperties?.developerModeStatus == "disabled" {
            return .needsYou("Developer Mode is off on the iPhone", next: "On the iPhone, open Settings, Privacy & Security, and turn on Developer Mode", .noDevMode)
        }
        return nil
    }

    /// True when `devicectl device info lockState --json-output` says that the iPhone is locked.
    static func isLocked(_ json: Data) -> Bool {
        struct Lock: Decodable { struct Result: Decodable { var passcodeRequired: Bool? }; var result: Result }
        return (try? JSONDecoder().decode(Lock.self, from: json))?.result.passcodeRequired == true
    }

    /// The version and build number of one app in the output of `devicectl device info apps`.
    static func installedApp(_ json: Data, bundleID: String) -> String? {
        struct List: Decodable {
            struct App: Decodable { var bundleIdentifier: String; var version: String?; var bundleVersion: String? }
            struct Result: Decodable { var apps: [App] }
            var result: Result
        }
        guard let a = (try? JSONDecoder().decode(List.self, from: json))?.result.apps.first(where: { $0.bundleIdentifier == bundleID }) else { return nil }
        return "\(a.version ?? "") (\(a.bundleVersion ?? ""))"
    }

    /// What the desk reads from a .mobileprovision. It is a signed message around a property list.
    /// `certificate`: the first one that it allows, as DER.
    static func profile(_ data: Data) -> (name: String, id: String, made: Date, ends: Date, certificate: Data?)? {
        guard let a = data.range(of: Data("<?xml".utf8)), let b = data.range(of: Data("</plist>".utf8), in: a.lowerBound..<data.endIndex),
              let d = try? PropertyListSerialization.propertyList(from: data[a.lowerBound..<b.upperBound], format: nil) as? [String: Any],
              let made = d["CreationDate"] as? Date, let ends = d["ExpirationDate"] as? Date else { return nil }
        return (d["Name"] as? String ?? "", d["UUID"] as? String ?? "", made, ends, (d["DeveloperCertificates"] as? [Data])?.first)
    }

    /// The date in "notAfter=Dec  1 10:00:00 2027 GMT" of openssl.
    static func certificateEnds(_ line: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "MMM d HH:mm:ss yyyy"
        let words = line.replacingOccurrences(of: "notAfter=", with: "").split(separator: " ").dropLast()
        return f.date(from: words.joined(separator: " "))
    }

    /// The iPhone among the devices of every relay. The newest report of each name counts. The one
    /// that runs what the desk installed is the iPhone of build.env, and the row then stays with its
    /// name. iOS gives each app the plain name "iPhone" or "iPad" for its device.
    static func phone(in devices: [RelayStatus.Device], _ p: Part?) -> RelayStatus.Device? {
        func commit(_ d: RelayStatus.Device) -> String? { ReleaseVersion(d.version ?? "")?.commit }
        func rank(_ d: RelayStatus.Device) -> [Int] {
            [p?.installedCommit != nil && commit(d) == p?.installedCommit ? 1 : 0, d.device == p?.device ? 1 : 0, (d.version ?? "").isEmpty ? 0 : 1,
             d.device.lowercased().contains("iphone") ? 1 : 0, d.seen ?? 0]
        }
        func newer(_ a: RelayStatus.Device, _ b: RelayStatus.Device) -> RelayStatus.Device {
            let e = (a.version ?? "").isEmpty
            return e == (b.version ?? "").isEmpty ? ((a.seen ?? 0) < (b.seen ?? 0) ? b : a) : e ? b : a
        }
        let known = devices.filter { d in ["iphone", "ipad"].contains { d.device.lowercased().contains($0) } }
        return Dictionary(known.map { ($0.device, $0) }, uniquingKeysWith: newer).values
            .max { (rank($0) + [0]).lexicographicallyPrecedes(rank($1) + [$0.device > $1.device ? 1 : 0]) }
    }

    /// The version that counts for the iPhone. The desk installs a release only once, so a report
    /// cannot start it again. After an install, a report from before it is old news, and the clocks
    /// can differ by some minutes.
    static func phoneVersion(_ d: RelayStatus.Device, _ p: Part?, _ t: Target?) -> String {
        if let p, let at = p.installed, p.installedCommit == t?.commit || TimeInterval(d.seen ?? 0) < at.timeIntervalSince1970 + 600 { return p.version }
        return d.version ?? ""
    }

    /// Why the iPhone app cannot be replaced now. `relays`: the name of each relay that answers, and
    /// how many requests wait there. nil: the relay does not say.
    static func phoneHold(_ relays: [(name: String, pending: Int?)]) -> String? {
        if relays.isEmpty { return "No relay answers, so a request can be open on the iPhone" }
        if let r = relays.first(where: { ($0.pending ?? 0) > 0 }) { return "Waits for an open request on \(r.name)" }
        return relays.first { $0.pending == nil }.map { "\($0.name) does not say if a request is open. Update \($0.name) first" }
    }

    // MARK: The command line

    /// What `agent-sign-desk update now`, `update retry <part>`, and `phone upload` ask of the
    /// running desk.
    enum Request: Equatable {
        case all
        case retry(String)
        case upload

        var line: String {
            switch self {
            case .all: return "now"
            case .retry(let part): return "retry \(part)"
            case .upload: return "upload"
            }
        }

        init?(_ line: Substring) {
            if line == "now" { self = .all } else if line == "upload" { self = .upload } else if line.hasPrefix("retry "), line.count > 6 { self = .retry(String(line.dropFirst(6))) } else { return nil }
        }
    }
}

extension RelayStatus.Update {
    /// A relay that says nothing about its updater.
    static let none = try! JSONDecoder().decode(RelayStatus.Update.self, from: Data(#"{"mode":"off","state":"idle"}"#.utf8))
}
