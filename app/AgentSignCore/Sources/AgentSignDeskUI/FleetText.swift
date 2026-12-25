import AgentSignCore
import Foundation

/// Every word about updates: the line for the whole system, one row for each part, and what the
/// overview, the menu and the command line say. No side effects.
///
/// A relay reports its version and its errors, and a program there could change them. So a version goes
/// only into a row, or into a sentence when it has the form 1.4.0. The raw texts are for the details only.
/// No button and no command holds a word that another part said.
///
/// The marks have one rule. Gray: it goes on by itself. Amber: a person must do one thing. Red: it was refused,
/// or it does not work any more.
public enum FleetText {
    /// The state of the whole system. The first one that is true wins, in this order.
    public enum Kind: String, CaseIterable {
        case noSigners, unavailable, checking, unchecked, refused, rewritten, stopped, checkFailed, waiting, running, needsYou, left, available
        case behind, profile, finish, mismatch, signers, signing, notARelease, done, current
    }

    public struct Line: Equatable {
        public var kind: Kind
        /// Plain: no mark, because the words say it.
        public var tone: Tone
        public var title: String
        public var sentence = ""
        /// Stands on its own line, after `sentence` and `commandLead`.
        public var command: String?
        public var button: FleetButton?
        /// The part that it is about.
        public var part: String?

        static let commandLead = "Run this in the source folder:"
        public var whole: String { command == nil ? sentence : [sentence, Self.commandLead].filter { !$0.isEmpty }.joined(separator: " ") }
        /// For the command line.
        public var text: String { [whole.isEmpty ? title : "\(title). \(whole)", command].compactMap { $0 }.joined(separator: "\n") }
    }

    public struct Row: Equatable {
        public var tone: Tone
        public var state: String
        /// The open row: one sentence, a command, a gray note, and at most two buttons. With none of
        /// them, it shows the facts.
        public var sentence: String?
        public var command: String?
        public var note: String?
        public var buttons: [FleetButton] = []
        /// What the line says when this part needs a person, or is the last one left.
        public var short: String?

        init(_ tone: Tone, _ state: String, _ sentence: String? = nil, command: String? = nil, note: String? = nil, _ buttons: [FleetButton] = [], short: String? = nil) {
            (self.tone, self.state, self.sentence, self.command, self.note, self.buttons, self.short) = (tone, state, sentence, command, note, buttons, short)
        }
    }

    // MARK: - Counting

    /// Those that this Mac updates.
    static func counted(_ f: FleetSnapshot) -> [PartSnapshot] { f.parts.filter { $0.phase != .notChosen } }

    /// It has what the release has. An iPhone with the App Store version counts: only the owner submits
    /// there. So does an app that ends soon: it is the right one, and it needs a fresh copy.
    public static func isDone(_ p: PartSnapshot) -> Bool { p.state == .current || [.appStore, .expires, .ended].contains(p.phase) }

    /// The number beside Updates: the parts that are behind, and those that need a person. A part that nobody
    /// could compare with a release is not known to be behind.
    public static func count(_ f: FleetSnapshot, _ time: ListTime) -> Int {
        func needs(_ t: Tone) -> Bool { t == .notice || t == .danger }
        var ids = Set(counted(f).filter { p in
            needs(row(p, in: f, time).tone) || (f.target != nil && !isDone(p) && ![.noRelease, .notSeen, .unchecked].contains(p.phase))
        }.map(\.id))
        // What the line says alone is about this Mac.
        let line = line(f, time)
        if needs(line.tone), line.part == nil, line.kind != .stopped { ids.insert(f.parts.first { $0.kind == .mac }?.id ?? "") }
        return ids.count
    }

    public static func allDone(_ f: FleetSnapshot) -> Bool { counted(f).allSatisfy(isDone) }

    /// How far each part is, for the bar. Nil: there is nothing to show.
    public static func bar(_ f: FleetSnapshot) -> [Double]? {
        let parts = counted(f)
        guard f.started, f.target != nil, f.canUpdate, parts.contains(where: { !isDone($0) && $0.phase != .behind }) else { return nil }
        // Without a good check, no part has begun.
        if parts.allSatisfy({ [.behind, .unchecked, .noRelease, .notSeen].contains($0.phase) }) { return nil }
        return parts.map(progress)
    }

    private static func progress(_ p: PartSnapshot) -> Double {
        if isDone(p) { return 1 }
        switch p.phase {
        // Two of its four steps are done, but only the first one counts until Apple has it.
        case .ready: return 0.25
        case .noAnswer: return p.sent == nil ? 0.25 : 0.5
        case .inTestFlight, .sent: return 0.75
        case .restarting: return 2.0 / 3
        default: break
        }
        guard p.state == .updating else { return 0 }
        return max(0.08, p.step.map { Double($0.number - 1) / Double($0.of) } ?? 0)
    }

    // MARK: - The line

    /// `hasRequest`: a request waits on this Mac, so a button can show it.
    public static func line(_ f: FleetSnapshot, _ time: ListTime, hasRequest: Bool = false) -> Line {
        let parts = counted(f), done = parts.filter(isDone), open = parts.filter { !isDone($0) }
        let version = f.target?.release ?? VersionText.clean(f.version)
        let progress = "Update \(version): \(done.count) of \(parts.count) done", upToDate = f.parts.contains { [.appStore, .notChosen].contains($0.phase) }
            ? "Everything that this Mac updates is up to date (\(version))" : "Everything is up to date (\(version))"
        let runs = parts.contains { $0.state == .updating && !isSlow($0, time) }
        let isNew = f.doneAt.map { (0..<86_400).contains(time.instant.timeIntervalSince($0)) } ?? false

        // The release.
        switch f.release {
        case .noSigners: return Line(kind: .noSigners, tone: .notice, title: "Updates are off", sentence: "The list of trusted signers is missing.", command: install)
        case .unavailable: return Line(kind: .unavailable, tone: .notice, title: "This Mac cannot update itself", sentence: "It was not installed from a release.", command: install)
        case .checking where !runs: return Line(kind: .checking, tone: .busy, title: "Checking for updates")
        // After a restart, an update that goes on, or that just ended, says more.
        case .unchecked where f.target == nil || !(open.isEmpty ? isNew : f.started):
            return Line(kind: .unchecked, tone: .gray, title: "Not checked yet", sentence: "Click Check now to look for a release.")
        case .refused:
            return Line(kind: .refused, tone: .danger, title: "Update refused",
                        sentence: "The newest version is not signed by a key you trust. Every part stays as it is. Do not install it by hand.", button: .details)
        case .rewritten:
            return Line(kind: .rewritten, tone: .danger, title: "Update refused",
                        sentence: "The update history was rewritten. Every part stays as it is. Do not install it by hand.", button: .details)
        case .stopped where !open.isEmpty:
            return Line(kind: .stopped, tone: .notice, title: "Update \(version) stopped",
                        sentence: "No relay answers. Start one, or connect this Mac to its network.")
        case .checkFailed(let next):
            if !f.checksByItself { return Line(kind: .checkFailed, tone: .notice, title: "Could not check for updates", sentence: "Click Check now to try again.") }
            return Line(kind: .checkFailed, tone: .gray, title: "Could not check for updates",
                        sentence: at("Agent Sign tries again", next, time).ifEmpty("Agent Sign tries again by itself.").trimmingCharacters(in: .whitespaces))
        default: break
        }

        // The update.
        if !open.isEmpty {
            let rows = parts.map { ($0, row($0, in: f, time)) }, needs = rows.filter { [.notice, .danger].contains($0.1.tone) }
            let behind = open.filter { $0.phase == .behind }
            if open.contains(where: { $0.phase == .request }) {
                return Line(kind: .waiting, tone: .gray, title: progress, sentence: hasRequest ? "A request waits for your answer." : "It goes on after the open request.",
                            button: hasRequest ? .showRequest : nil)
            }
            if parts.contains(where: { $0.phase == .restarting }) {
                return Line(kind: .running, tone: .busy, title: progress, sentence: "This Mac restarts now. This window comes back.")
            }
            if runs || (f.started && open.contains { [.queued, .unchecked, .notSeen].contains($0.phase) } && needs.allSatisfy { isDone($0.0) }) {
                return Line(kind: .running, tone: .busy, title: progress)
            }
            if let (part, first) = needs.first(where: { !isDone($0.0) }) {
                let more = needs.count - 1
                // Without the button, nothing could start the parts that wait for a click.
                return Line(kind: .needsYou, tone: first.tone, title: progress, sentence: (first.short ?? "\(name(part)) needs you.") + (more > 0 ? " \(more) more below." : ""),
                            button: behind.isEmpty ? nil : .updateAll, part: part.id)
            }
            if behind.isEmpty {
                let one = open.count == 1 ? open[0] : nil
                return Line(kind: .left, tone: .gray, title: progress,
                            sentence: one.map { row($0, in: f, time).short ?? "\(name($0)) is left. It goes on by itself." } ?? "\(open.count) parts are left. They go on by themselves.",
                            part: open[0].id)
            }
            if parts.contains(where: { $0.kind == .mac && isDone($0) }) {
                return Line(kind: .behind, tone: .gray, title: behind.count == 1 ? "1 part is behind" : "\(behind.count) parts are behind",
                            sentence: "The newest release is \(version).", button: .updateAll, part: behind[0].id)
            }
            return Line(kind: .available, tone: .plain, title: "Update \(version) is \(f.readyUpdate == nil ? "available" : "ready")",
                        sentence: "Signed by a key you trust. \(open.count == 1 ? "1 part" : "\(open.count) parts") to update.", button: .updateAll)
        }

        // Every part is current.
        if let p = parts.first(where: { [.expires, .ended].contains($0.phase) }) {
            let row = row(p, in: f, time)
            return Line(kind: .profile, tone: row.tone, title: p.phase == .ended ? "The iPhone app no longer opens" : "The iPhone app ends soon", sentence: row.short ?? "", part: p.id)
        }
        if f.notes.contains(.startFile) {
            return Line(kind: .finish, tone: .notice, title: "Finish the update of this Mac", sentence: "This version has a new start file.", command: install)
        }
        if f.notes.contains(.mismatch) {
            return Line(kind: .mismatch, tone: .notice, title: "Finish the update of this Mac", sentence: "The app and its update record do not agree.", command: install)
        }
        if f.notes.contains(.signers) {
            return Line(kind: .signers, tone: .gray, title: "The trusted signers differ",
                        sentence: "Updates still work. This version names other signing keys than this Mac trusts.",
                        button: .details)
        }
        if let p = parts.first(where: { $0.phase == .signing }) {
            return Line(kind: .signing, tone: .notice, title: "Signing for TestFlight ends soon",
                        sentence: (p.ends.map { "It ends on \(time.shortDay($0)). " } ?? "") + "After that, this Mac can send no version. Renew the certificate or the profile.", part: p.id)
        }
        if f.release == .notARelease { return Line(kind: .notARelease, tone: .ok, title: upToDate) }
        if isNew, let at = f.doneAt {
            return Line(kind: .done, tone: .ok, title: upToDate, sentence: "\(f.doneParts == 1 ? "1 part" : "\(f.doneParts) parts") updated \(time.recent(at)).")
        }
        // The checks run each 6 hours, so an old one is a reason to click.
        let old = f.checkedAt.flatMap { time.instant.timeIntervalSince($0) > 86_400 ? $0 : nil }
        return Line(kind: .current, tone: .ok, title: upToDate, sentence: old.map { "The last check was \(time.moment($0))." } ?? "")
    }

    private static let install = "./install.sh --mac"

    /// "Agent Sign tries again at 10:05. ". Empty with no time that is still to come.
    private static func at(_ what: String, _ next: Date?, _ time: ListTime) -> String {
        next.flatMap { $0 > time.instant ? "\(what) at \(time.moment($0)). " : nil } ?? ""
    }

    // MARK: - A part

    /// A relay has the name that the owner accepted at the pairing.
    public static func name(_ p: PartSnapshot) -> String {
        switch p.kind {
        case .relay, .macRelay: return p.name
        case .mac: return "This Mac"
        case .phone: return "iPhone"
        }
    }

    /// The version at the end of a row.
    public static func version(_ v: String) -> String {
        guard let r = ReleaseVersion(v) else { return v.isEmpty ? "" : VersionText.clean(v) }
        guard let commit = r.commit else { return "Own build" }
        return r.release == "0.0.0" ? String(commit.prefix(7)) : VersionText.clean(v)
    }

    /// A version for a sentence. Nil: it has not the form 1.4.0, so it could be any word.
    private static func release(_ v: String) -> String? {
        let r = v.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return r.range(of: #"\A[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}\z"#, options: .regularExpression) != nil && r != "0.0.0" ? r : nil
    }

    static let slowTime: TimeInterval = 2 * 3600, lateTime: TimeInterval = 86_400
    /// An error of a relay often goes away after its restart.
    static let errorTime: TimeInterval = 600

    /// Apple still checks after two hours.
    private static func isSlow(_ p: PartSnapshot, _ time: ListTime) -> Bool {
        p.phase == .appleChecks && p.sent.map { time.instant.timeIntervalSince($0) > slowTime } ?? false
    }

    /// The command that lets a relay take the release. Only root there can do it. It pins the keys that
    /// may sign updates on that server, so its commit is one that this Mac has checked, never one that
    /// a relay named.
    static func enable(_ f: FleetSnapshot) -> String? {
        guard f.checked, f.canUpdate, f.release != .refused, f.release != .rewritten, let commit = f.target?.commit,
              commit.range(of: #"\A[0-9a-f]{40}([0-9a-f]{24})?\z"#, options: .regularExpression) != nil else { return nil }
        guard let repo = f.repo else { return "sudo agent-sign-update enable \(commit)" }
        // Nothing that a shell reads in another way.
        guard repo.range(of: #"\Ahttps://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._/~-]+\z"#, options: .regularExpression) != nil else { return nil }
        return "sudo agent-sign-update enable \(commit) --repo \(repo)"
    }

    static let usualSource = "https://github.com/evanmroche/agent-sign.git"

    /// The address that a server can use, for a source that is not the usual one. Git also takes the form
    /// git@host:path, which needs a key that a server does not have.
    public static func publicSource(_ url: String) -> String? {
        var u = url.trimmingCharacters(in: .whitespacesAndNewlines)
        for p in ["ssh://git@", "git@"] where u.hasPrefix(p) {
            let rest = u.dropFirst(p.count)
            guard let end = rest.firstIndex(where: { $0 == ":" || $0 == "/" }) else { return u }
            u = "https://\(rest[..<end])/\(rest[rest.index(after: end)...])"
        }
        func plain(_ s: String) -> String { s.hasSuffix(".git") ? String(s.dropLast(4)) : s }
        return plain(u) == plain(usualSource) ? nil : u
    }

    /// With no default, so a new phase does not compile until it has words.
    public static func row(_ p: PartSnapshot, in f: FleetSnapshot, _ time: ListTime) -> Row {
        let name = name(p), new = f.target?.release ?? "the new version", New = f.target?.release ?? "The new version"
        let testFlight = p.kind == .phone && f.phone.testFlight
        let the = p.kind == .phone ? "The iPhone" : name
        let stays = "\(the) stays on \(release(p.version) ?? "its version") and works as before."
        func next(_ what: String) -> String { let s = at(what, p.nextTry, time); return s.isEmpty ? "" : " " + s.dropLast() }
        func steps(_ words: String, _ after: String = "") -> Row {
            Row(.busy, words + (p.step.map { ", step \($0.number) of \($0.of)" } ?? "") + after)
        }
        let retry = FleetButton.retry("Try again")
        /// A failed part that tries again by itself needs nobody.
        let retries = p.state == .failed && !p.stopped && p.nextTry != nil, failed: Tone = retries ? .gray : .notice
        func again(_ who: String = "It") -> String { retries ? next("\(who) tries again").ifEmpty(" \(who) tries again by itself.") : "" }

        if p.unpaired, p.state != .current, p.kind == .relay || p.kind == .macRelay {
            return Row(.danger, "Does not know this Mac. Pair it again.", nil, [.pair],
                       short: "\(name) needs you: pair it again.")
        }

        if p.kind == .mac, f.release == .unavailable {
            // The line above has the command.
            return Row(.notice, "Cannot update itself")
        }

        switch p.phase {
        case .current: return Row(.ok, "Up to date")
        case .unchanged: return Row(.ok, "Up to date. \(New) changed nothing here.")
        case .behind:
            if p.kind == .mac, ReleaseVersion(p.version).map({ $0.commit == nil }) ?? false { return Row(.gray, "Your own build. A release replaces it.") }
            switch p.kind {
            // iOS installs it later, after the owner sent it.
            case .phone where testFlight: return Row(.gray, p.hasCopy ? "Ready to send to TestFlight" : "Goes to TestFlight")
            case .mac where f.hasPrepared, .phone where p.hasCopy: return Row(.gray, "Ready to install")
            case .mac where f.isPreparing: return Row(.busy, "Gets ready to install")
            // The relays build on their own machine.
            case .relay, .macRelay, .mac, .phone: return Row(.gray, "Installs in a few minutes")
            }
        case .queued: return Row(.gray, "Waits for \(waitsFor(p, f))")
        case .noRelease: return Row(.gray, "No release to compare with yet", f.canUpdate ? "Click Check now." : nil)
        case .unchecked: return Row(.gray, "Not checked")
        case .noRelay: return Row(.gray, "Waits until a relay answers")
        case .interrupted:
            return Row(.gray, "The update stopped in the middle." + next("Tries again"), stays, [retry, .details],
                       short: "The update of \(p.kind == .phone ? "the iPhone" : name) stopped in the middle." + next("It tries again"))
        case .notSeen: return Row(.gray, "Version not known yet")
        case .unknown:
            let ask = p.kind == .phone ? "Open Agent Sign on the iPhone once. To put \(new) there now, click Replace."
                : "To put \(new) there, click Replace."
            return Row(.notice, "Version not known", ask, [.retry("Replace")], short: "The version of \(p.kind == .phone ? "the iPhone" : name) is not known.")
        case .ownBuild:
            if p.kind == .mac { return Row(.gray, "Your own build. A release replaces it.") }
            return Row(.notice, "Your own build", "To put \(new) in its place, click Replace.", [.retry("Replace")],
                       short: "\(the) has your own build.")

        // The steps.
        case .asked: return steps("Asked to check for the update")
        case .checking: return steps("Checking the release")
        case .unpacking: return steps("Unpacking")
        case .building: return steps(p.kind == .phone ? "Building the app" : "Building")
        case .installing:
            if p.kind == .phone { return steps("Installing", ". The app closes for a moment.") }
            return steps(p.kind == .mac ? "Replacing the app" : "Installing")
        case .testing: return steps("Testing the new version")
        case .checkingVersion: return steps("Checking the version")
        case .archiving: return steps("Building")
        case .sending: return steps("Sending to Apple")
        case .restarting: return Row(.busy, "Restarts now. This window comes back.")
        case .request: return Row(.gray, "Waits for a request to end")

        // Relays.
        case .notYet:
            return Row(.gray, "Does not see \(new) yet." + next("Asks again"), short: "\(name) is left. It does not see \(new) yet.")
        case .local:
            // The command also takes the ID of the relay, for a name that a shell reads in another way.
            return Row(.gray, "The Mac that it runs on updates it", "Nothing to do here, unless \(name) runs on this Mac. Then run this once:",
                       command: "agent-sign-desk local \(HostName.isValid(name) ? name : p.id) http://127.0.0.1:7443", short: "\(name) is left. The Mac that it runs on updates it.")
        case .off:
            let command = enable(f)
            return Row(.notice, "Updates are off on this relay",
                       command == nil ? "Click Check now first." : "Run this once on \(name):", command: command,
                       note: command == nil ? nil : "This is release \(new), which this Mac has checked.",
                       short: "\(name) needs you: turn updates on there, once.")
        case .unreadable:
            return Row(.notice, "Cannot read the state of its updater", "A new check writes it again. Run this on \(name):", command: "sudo agent-sign-update now",
                       short: "\(name) needs you: run one command there.")
        case .error:
            guard let since = p.troubleSince, time.instant.timeIntervalSince(since) > errorTime else {
                return Row(.gray, "Answered with an error", "This Mac asks again each minute.", [.details],
                           short: "\(name) answered with an error. This Mac asks again each minute.")
            }
            return Row(.notice, "Answers with an error", "It has not stopped for more than 10 minutes. Pair this Mac with \(name) again.", [.pair, .details],
                       short: "\(name) answers with an error. Pair it again.")
        case .noGo:
            return Row(.notice, "Go is missing on this Mac", "Run this on this Mac:", command: "brew install go", [retry],
                       short: "This Mac needs Go to build its relay.")
        case .asRoot:
            return Row(.notice, "Installed as root",
                       "Run this in the source folder to put your own in its place, then click Try again:",
                       command: "sudo launchctl bootout system/agent-sign.relay; sudo rm /Library/LaunchDaemons/agent-sign.relay.plist && ./install.sh --relay",
                       note: "If the new relay has another relay ID, pair your devices with it again.", [retry], short: "Root installed the relay on this Mac, so this app cannot update it.")
        case .notFound:
            return Row(.notice, "This Mac cannot update it", "Agent Sign did not find how this relay was installed. Run this in the source folder, without sudo:",
                       command: "./install.sh --relay", [retry], short: "This Mac did not find how its relay was installed.")
        case .away:
            if p.kind == .phone {
                return Row(.gray, "Connect or unlock your iPhone",
                           "Use the cable, or the same Wi-Fi as this Mac.",
                           [.retry("Try now")], short: phoneLeft)
            }
            if p.state == .current { return Row(.ok, "Up to date. Cannot reach it now.") }
            if p.kind == .macRelay, p.state != .waiting {
                return Row(.notice, "Does not run on this Mac", "Run this on this Mac to start it, then click Try again:",
                           command: "launchctl kickstart gui/$(id -u)/agent-sign.relay || launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/agent-sign.relay.plist", [retry, .details], short: "The relay on this Mac does not run.")
            }
            return Row(.gray, "Cannot reach. It updates when it answers again.", short: "\(name) is away. It updates when it answers again.")

        // It did not work.
        case .failed:
            if testFlight {
                return Row(failed, "The app did not get to TestFlight", stays + again("This Mac").ifEmpty(look), [retry, .details], short: phoneFailed + again())
            }
            switch p.kind {
            case .phone: return Row(failed, "The app did not build", stays + again().ifEmpty(look), [retry, .details], short: phoneFailed + again())
            case .mac: return Row(failed, "\(New) did not build", stays + again().ifEmpty(look), [retry, .details], short: "This Mac did not update." + again())
            case .relay where p.stopped: return allow(p, f, .notice, "\(New) could not be installed", stays, short: "\(name) did not update.")
            case .relay, .macRelay: return Row(failed, "\(New) could not be installed", stays + again().ifEmpty(look), [retry, .details], short: "\(name) did not update." + again())
            }
        case .notInstalled: return Row(failed, "The app could not be installed", stays + again().ifEmpty(look), [retry, .details], short: phoneFailed + again())
        case .wentBack:
            let old = release(p.version), state = "\(New) did not start, so \(old ?? "the old version") is back"
            let short = "\(name) went back to \(old ?? "the old version")."
            switch p.kind {
            case .mac, .phone:
                return Row(.notice, state, "Agent Sign Desk works, with the old version. It does not try \(new) again by itself.", [.retry("Try \(new) again"), .details], short: short)
            case .macRelay:
                return Row(.notice, state, "\(name) works, with the old version.", [retry, .details], short: short)
            case .relay:
                return allow(p, f, .notice, state, "\(name) works, with the old version.", short: short)
            }
        case .timeout:
            if p.kind == .phone {
                return Row(.notice, "Apple did not finish its check", "Look at \(p.build.map { "build \($0)" } ?? "the build") in App Store Connect. Then click Try again, and this Mac builds a new copy.",
                           [.openAppStoreConnect, retry], short: "Apple did not finish its check of the iPhone app.")
            }
            return Row(failed, "No news for 45 minutes",
                       "\(name) did not say that it runs \(new). " + (retries ? "To look at its updater, run this on \(name):" : "Look at its updater. Run this on \(name), then click Try again:"),
                       command: "sudo agent-sign-update status", note: retries ? String(again().dropFirst()) : nil, [retry, .details], short: "\(name) did not update." + again())
        case .restart:
            return Row(.notice, "\(New) is installed", "Restart Agent Sign Desk to use it.", [.restart], short: "Restart Agent Sign Desk to use \(new).")

        // The iPhone app.
        case .locked: return Row(.gray, "Unlock your iPhone. The new app is ready.", nil, [.retry("Try now")],
                                   short: "The iPhone is left. It updates when you unlock it.")
        case .battery:
            return Row(.gray, "Connect this Mac to power. The battery is below 30%.", short: "The iPhone is left. It updates when this Mac is on power.")
        case .notTrusted:
            return Row(.notice, "The iPhone does not trust this Mac", "Connect the cable, unlock the iPhone, and tap Trust.", [retry], short: "The iPhone needs you: tap Trust.")
        case .noDevMode:
            return Row(.notice, "Developer Mode is off",
                       "On the iPhone, open Settings, Privacy & Security, Developer Mode, and turn it on. The iPhone restarts once.", [retry],
                       short: "The iPhone needs you: turn on Developer Mode.")
        case .noXcode:
            if testFlight {
                return Row(.notice, "TestFlight needs Xcode 26 or newer",
                           "Install or update Xcode, open it once, then click Try again.", [.openAppStore, retry],
                           short: "This Mac needs Xcode 26 to build the iPhone app.")
            }
            let short = "This Mac needs Xcode to build the iPhone app."
            if f.phone.hasXcode {
                return Row(.notice, "Xcode is not chosen on this Mac", "Run this on this Mac:", command: "sudo xcode-select -s /Applications/Xcode.app", [retry], short: short)
            }
            return Row(.notice, "Xcode is missing on this Mac", "Install Xcode, and open it once.", [.openAppStore, retry], short: short)
        case .noXcodeGen:
            return Row(.notice, "xcodegen is missing on this Mac", "Run this on this Mac:", command: "brew install xcodegen", [retry],
                       short: "This Mac needs xcodegen to build the iPhone app.")
        case .noSettings:
            return Row(.notice, f.phone.hasSettings ? "The build settings are not complete" : "The build settings are missing",
                       "The file ~/.config/agent-sign/build.env needs your team ID and bundle ID. The README of the app says how.", [.showBuildSettings, retry],
                       short: "The iPhone app needs its build settings.")
        case .noIdentity:
            return Row(.notice, "Xcode has no signing certificate", "In Xcode, open Settings, Accounts, and sign in with your Apple account.", [.openXcode, retry],
                       short: "Xcode needs a signing certificate.")
        case .notChosen:
            return Row(.gray, (release(p.version).map { "Runs \($0). " } ?? "") + "This Mac does not update it.", "To update it from here, put its ID as AGENT_SIGN_DEVICE in ~/.config/agent-sign/build.env. This shows the ID:",
                       command: "xcrun devicectl list devices", [retry])
        case .expires, .ended: return ends(p, f, time)

        // TestFlight.
        case .ready:
            let what = p.build.map { "Version \(new), build \($0). " } ?? "Version \(new). "
            return Row(.notice, "Ready to send to TestFlight",
                       "\(what)After you send it, iOS picks the time of the install, also while a request is open.",
                       [.send], short: "The iPhone app is ready to send to TestFlight.")
        case .appleChecks:
            if isSlow(p, time) {
                return Row(.gray, "Apple still checks it", "This can take hours.", short: "The iPhone is left. Apple still checks the app.")
            }
            return steps("Apple checks it")
        case .inTestFlight, .sent:
            if p.state == .updating, p.phase == .inTestFlight { return steps("In TestFlight") }
            let short = "The iPhone is left. Open TestFlight on it and tap Update."
            let isLate = p.ready.map { time.instant.timeIntervalSince($0) > lateTime } ?? false
            // Nobody could ask Apple how its check ended, so the row does not claim it.
            if p.phase == .sent {
                return Row(isLate ? .notice : .gray, isLate ? "The iPhone does not have \(new) yet" : "Sent to Apple",
                           "When TestFlight on your iPhone shows \(new), tap Update. Then open Agent Sign once. If Apple refused it, click Try again.", [retry], short: short)
            }
            if isLate { return Row(.notice, "The iPhone does not have \(new) yet", "Open TestFlight on your iPhone and tap Update. Then open Agent Sign once.", short: short) }
            return Row(.gray, "Open TestFlight on your iPhone and tap Update", "Then open Agent Sign once.", short: short)
        case .appStore:
            return Row(.gray, "Runs \(release(p.version) ?? "another version") from the App Store. \(new) is in TestFlight.",
                       "To put it in the App Store, submit it yourself in App Store Connect.", [.openAppStoreConnect])
        case .noAnswer:
            return Row(.gray, "Cannot reach Apple." + next("Tries again"), nil, [retry],
                       short: "The iPhone is left. Apple does not answer." + next("This Mac tries again"))
        case .refused:
            return Row(.notice, "Apple refused the version", "\(stays) Details has Apple’s reason. Then click Try again, and this Mac builds a new copy.", [retry, .details],
                       short: "Apple refused the iPhone app.")
        case .badKey:
            return Row(.notice, "The upload key does not work", "Make a new one in App Store Connect and add it in Settings. Then click Try again.", [.openSettings, retry],
                       short: "The iPhone app needs a new upload key.")
        case .noKey:
            return Row(.notice, "There is no upload key", nil, [.addKey], short: "The iPhone app needs an upload key.")
        case .keyClosed:
            return Row(.notice, "The upload key did not open", "Nothing was sent. Unlock this Mac, and it tries again. If that does not help, add the key again in Settings.",
                       [.openSettings, retry], short: "The upload key did not open.")
        case .agreement:
            return Row(.notice, "Apple waits for you", "Accept the new agreement in App Store Connect. Then click Try again.", [.openAppStoreConnect, retry],
                       short: "Apple waits for you in App Store Connect.")
        case .signing:
            if p.state == .current {
                return Row(.notice, "Up to date. Signing for TestFlight ends \(p.ends.map { "on \(time.shortDay($0))" } ?? "soon")",
                           "After that, this Mac can send no version. Renew the certificate or the profile on Apple’s developer site, and install it on this Mac.")
            }
            return Row(.notice, "The app cannot be signed for TestFlight",
                       "A certificate or a profile is missing or ended. Renew it on Apple’s developer site, install it on this Mac, then click Try again.", [retry, .details],
                       short: "The iPhone app cannot be signed.")
        case .badDelivery:
            return Row(.notice, "This Mac cannot read how to update the iPhone",
                       "Nothing starts for the iPhone. Correct the file phone-delivery.json, or delete it. With no file, this Mac installs the app with Xcode.", [.showDelivery],
                       short: "This Mac cannot read how to update the iPhone.")
        }
    }

    private static let look = " Open Details for the reason, then click Try again."
    private static let phoneLeft = "The iPhone is left. It updates when you connect or unlock it."
    private static let phoneFailed = "The iPhone app did not update."

    /// A relay skips a release that failed there. Only its owner can lift that, so the button alone would do nothing.
    private static func allow(_ p: PartSnapshot, _ f: FleetSnapshot, _ tone: Tone, _ state: String, _ sentence: String, short: String) -> Row {
        guard let command = enable(f), let new = f.target?.release else { return Row(tone, state, "\(sentence) Click Check now first.", [.details], short: short) }
        return Row(tone, state, "\(sentence) To try \(new) again, run this on \(p.name), then click Try again:", command: command, [.retry("Try again"), .details], short: short)
    }

    /// The app on the iPhone stops, whatever its version.
    private static func ends(_ p: PartSnapshot, _ f: FleetSnapshot, _ time: ListTime) -> Row {
        let day = p.ends.map(time.shortDay), ended = p.phase == .ended
        let state = ended ? "The app no longer opens" : day.map { "The app opens only until \($0)" } ?? "The app ends soon"
        let fact = ended ? day.map { "Its time ended on \($0). " } ?? "" : day.map { "It opens only until \($0). " } ?? ""
        guard f.phone.testFlight else {
            return Row(ended ? .danger : .notice, state, ended ? "\(fact)Connect or unlock the iPhone, then install the app again. Your keys stay."
                        : "Connect or unlock the iPhone, and this Mac installs a fresh copy.",
                       [.retry("Install again")], short: "\(fact)Connect or unlock the iPhone.")
        }
        return Row(ended ? .danger : .notice, state,
                   ended ? fact + (p.hasCopy ? "Send a fresh copy." : "Make a fresh copy, then send it to TestFlight.") : p.hasCopy ? "Send a fresh copy." : "Make a fresh copy, then send it to TestFlight.",
                   [p.hasCopy ? .send : .retry("Make a fresh copy")], short: "\(fact)Send a fresh copy.")
    }

    /// The part before it that is not settled.
    private static func waitsFor(_ p: PartSnapshot, _ f: FleetSnapshot) -> String {
        func isOpen(_ q: PartSnapshot) -> Bool { q.state == .updating || [.request, .queued, .notSeen].contains(q.phase) }
        let before = f.parts.prefix(while: { $0.id != p.id })
        // The iPhone comes after this Mac, which can itself wait for the relays.
        if p.kind == .phone, before.contains(where: { $0.kind == .mac && isOpen($0) }) { return "this Mac" }
        if before.contains(where: { $0.kind == .relay && isOpen($0) }) { return "the relays" }
        if p.kind == .mac || p.kind == .phone, before.contains(where: { $0.kind == .macRelay && isOpen($0) }) { return "the relays" }
        return "another step on this Mac"
    }

    /// The first part that needs a person. Its row is open when the page appears.
    static func firstThatNeedsYou(_ f: FleetSnapshot, _ time: ListTime) -> PartSnapshot? {
        f.parts.first { p in
            let row = row(p, in: f, time)
            return [.notice, .danger].contains(row.tone) && (row.sentence != nil || !row.buttons.isEmpty)
        }
    }

    // MARK: - The switch

    /// Only what the switch does not do. Nil: it does what it says.
    public static func automatic(_ f: FleetSnapshot) -> String? {
        f.automatic && f.phone.testFlight && !f.phone.sendsAlone ? "The iPhone app still waits for your \(f.phone.opener)." : nil
    }

    // MARK: - Other places

    /// What the overview and the menu say. Nil: nothing is left to say, or the page alone says it.
    public struct Notice: Equatable {
        public enum Kind { case ready, running, needsYou, left, done }
        public var kind: Kind
        public var tone: Tone
        public var title: String
        public var second: String
        /// The part whose row opens.
        public var part: String?
    }

    public static func notice(_ f: FleetSnapshot, _ time: ListTime) -> Notice? {
        let l = line(f, time)
        func make(_ kind: Notice.Kind, _ second: String? = nil, part: String? = nil) -> Notice {
            Notice(kind: kind, tone: l.tone, title: l.title, second: second ?? l.sentence, part: part ?? l.part)
        }
        switch l.kind {
        case .available, .behind: return make(.ready)
        case .waiting, .running:
            guard l.kind == .running, let p = counted(f).first(where: { $0.state == .updating }) else { return make(.running) }
            let state = row(p, in: f, time).state
            return make(.running, "\(name(p)): \(state.prefix(1).lowercased())\(state.dropFirst())", part: p.id)
        case .left: return make(.left)
        case .done: return make(.done)
        case .noSigners, .unavailable, .refused, .rewritten, .stopped, .needsYou, .profile, .finish, .mismatch, .signing: return make(.needsYou)
        // It tries again by itself, or there is nothing to do.
        case .checkFailed, .signers, .checking, .unchecked, .notARelease, .current: return nil
        }
    }

    /// What VoiceOver says between two states of the page: a part that is done, a part that needs a
    /// person, and the end. No step.
    static func news(from old: FleetSnapshot, to new: FleetSnapshot, _ time: ListTime) -> [String] {
        guard old != new, old.target == new.target else { return [] }
        let parts = counted(new), done = parts.filter(isDone).count
        if done == parts.count, counted(old).contains(where: { !isDone($0) }) { return [line(new, time).title] }
        return parts.compactMap { p in
            guard let was = old.parts.first(where: { $0.id == p.id }) else { return nil }
            if isDone(p), !isDone(was) { return "\(name(p)) is done, \(done) of \(parts.count)" }
            let now = row(p, in: new, time)
            guard [.notice, .danger].contains(now.tone), ![.notice, .danger].contains(row(was, in: old, time).tone) else { return nil }
            return now.short
        }
    }

    /// A mark in words.
    static func spoken(_ tone: Tone) -> String {
        switch tone {
        case .ok: return "up to date"
        case .gray, .plain: return "waits"
        case .busy: return "updating"
        case .notice: return "needs attention"
        case .danger: return "problem"
        }
    }

    /// A row for VoiceOver: "lab-vm, needs attention, updates are off on this relay, version 1.3.2".
    static func spoken(_ p: PartSnapshot, _ row: Row) -> String {
        let state = row.state.prefix(1).lowercased() + row.state.dropFirst(), version = version(p.version)
        // "up to date, up to date" says nothing more.
        let mark = row.tone == .ok ? [] : [spoken(row.tone)]
        return ([name(p)] + mark + [state] + (version.isEmpty ? [] : [version == "Own build" ? "own build" : "version \(version)"])).joined(separator: ", ")
    }
}

/// A button of the page Updates. The titles are fixed, but for the release that this Mac checked. No
/// button submits anything to the App Store.
public struct FleetButton: Equatable {
    enum Does: Equatable {
        case updateAll, showRequest, details, retry, restart, send, addKey, openSettings, pair, openAppStore, openXcode, openAppStoreConnect, showBuildSettings, showDelivery
    }

    let title: String
    let does: Does

    static let updateAll = FleetButton(title: "Update everything", does: .updateAll), showRequest = FleetButton(title: "Show request", does: .showRequest)
    static let details = FleetButton(title: "Details", does: .details), restart = FleetButton(title: "Restart", does: .restart)
    static let send = FleetButton(title: "Send to TestFlight…", does: .send), addKey = FleetButton(title: "Add upload key…", does: .addKey)
    static let openSettings = FleetButton(title: "Open Settings", does: .openSettings), pair = FleetButton(title: "Pair again…", does: .pair)
    static let openAppStore = FleetButton(title: "Open App Store", does: .openAppStore), openXcode = FleetButton(title: "Open Xcode", does: .openXcode)
    static let openAppStoreConnect = FleetButton(title: "Open App Store Connect", does: .openAppStoreConnect)
    static let showBuildSettings = FleetButton(title: "Show in Finder", does: .showBuildSettings), showDelivery = FleetButton(title: "Show in Finder", does: .showDelivery)

    static func retry(_ title: String) -> FleetButton { FleetButton(title: title, does: .retry) }
}

private extension String {
    func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}
