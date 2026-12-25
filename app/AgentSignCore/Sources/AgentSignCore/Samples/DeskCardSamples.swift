#if DEBUG && os(macOS)
import SwiftUI

private typealias R = SampleRequest

/// The desk card with its real controller, and with a clock that stands still. It signs nothing.
@MainActor
struct DeskSample {
    /// The part of a 1280 x 720 screen that the menu bar and the Dock leave.
    static let smallScreen = CGRect(x: 0, y: 0, width: 1280, height: 620)

    var card: DeskCard
    /// The owner clicked the card.
    var keyboard = false
    /// The owner still types in another app.
    var typing = false
    var details = false
    var space: CGFloat = 670
    var change: (DeskCardController) -> Void = { _ in }

    init(_ review: Review, _ phase: RequestPhase = .notReady, key: String = "yk-git", left: Int = 48, with signsWith: RequestPhase.Waiting = .yubiKey,
         keyboard: Bool = false, typing: Bool = false, details: Bool = false, change: @escaping (DeskCardController) -> Void = { _ in }) {
        card = DeskCard(request: R.request(key, Data()), review: review, relay: R.relay.name, phase: phase,
                        deadline: Sample.now.addingTimeInterval(TimeInterval(left)))
        card.signsWith = signsWith
        if review.unknownHostKey != nil { card.trust = { _ in review } }
        (self.keyboard, self.typing, self.details, self.change) = (keyboard, typing, details, change)
    }

    private final class Clock { var now: TimeInterval = 1000 }

    var controller: DeskCardController {
        let clock = Clock(), typing = typing
        let own = UserDefaults(suiteName: "agent-sign-desk-sample-\(getpid())")!
        own.set(details, forKey: Theme.showDetailsKey)
        let c = DeskCardController(card, senses: .init(now: { clock.now }, date: { Sample.now }, lastKey: { typing ? clock.now : 0 }, lastClick: { 0 }), defaults: own)
        if card.phase.usesSmallPanel, !card.phase.isAnswerable { return c }
        c.ask(card)
        clock.now += 6
        c.tick()
        if keyboard { c.keyboard(true) }
        change(c)
        clock.now += 2
        c.tick()
        return c
    }

    var view: some View { DeskCardView(controller: controller, space: space) }
}

private extension RequestPhase {
    var isAnswerable: Bool { if case .signFailed = self { return true } else { return false } }
}

@MainActor
private func sample(_ id: String, ends: [String] = [], _ make: @escaping @MainActor () -> DeskSample) -> Sample {
    Sample(id, .panel, ends: ends) { make().view }
}

final class DeskCardSamples: SampleSet {
    static let commit = { @MainActor in R.commit { $0.caller?.chain = nil } }
    static let access = { @MainActor in R.access("yk-ca") }

    static func revoked() -> Review {
        var v = LoginCardSamples.unknown()
        if case .login(var f)? = v.facts {
            f.knownAs = []
            v.facts = .login(f)
        }
        v.refuse(.revoked(file: "~/.ssh/known_hosts"))
        return v
    }

    override var samples: [Sample] {
        let commit = Self.commit, access = Self.access
        return [
            sample("card.access.desk", ends: ["Return approves. Esc denies"]) { DeskSample(access(), keyboard: true) },
            sample("card.access.desk.8h", ends: ["I want 8 hours of access", "Esc denies"]) {
                DeskSample(access(), left: 44, keyboard: true) { $0.actions.pick(8 * 3600) }
            },
            sample("card.arming.typing", ends: ["Stop typing to answer"]) { DeskSample(commit(), left: 52, typing: true) },
            sample("desk.card.clicked", ends: ["Return approves. Esc denies"]) { DeskSample(commit(), keyboard: true) },
            sample("desk.card.tall", ends: ["Return approves. Esc denies"]) {
                let lines = (1...60).map { "Line \($0) of a long message." }.joined(separator: "\n")
                var s = DeskSample(R.commit("Fix the pod timer drift\n\n\(lines)"), keyboard: true, details: true)
                s.space = DeskPlace.space(DeskSample.smallScreen)
                return s
            },
            Sample("desk.card.scene.light") { Scene(isTerminal: false) { DeskSample(LoginCardSamples.unknown(), left: 54).view } },
            Sample("desk.card.scene.dark") { Scene(isTerminal: true) { DeskSample(commit()).view } },
            sample("refused.revoked", ends: ["ssh refuses it too"]) { DeskSample(Self.revoked(), .refused, left: 50, keyboard: true) },
            sample("card.login.unread", ends: ["on the server first"]) {
                var v = LoginCardSamples.unknown()
                if case .login(var f)? = v.facts {
                    (f.knownAs, f.unreadKnownHosts) = ([], "~/.ssh/known_hosts")
                    v.facts = .login(f)
                }
                return DeskSample(v)
            },
            sample("refused.noyubikey", ends: ["needs the key yk-git"]) { DeskSample(commit(), .noYubiKey(key: "yk-git"), left: 46, keyboard: true) },
            sample("desk.sample.ask", ends: ["it signs nothing"]) {
                let (request, review) = DeskSampleRequest.make(now: Sample.now)
                var s = DeskSample(review, left: 55, keyboard: true)
                (s.card.request, s.card.relay) = (request, DeskSampleRequest.relay.name)
                return s
            },
            sample("desk.sample", ends: ["Nothing was signed"]) {
                let (request, review) = DeskSampleRequest.make(now: Sample.now)
                var s = DeskSample(review, .ended(.sample))
                (s.card.request, s.card.relay) = (request, DeskSampleRequest.relay.name)
                return s
            },
        ]
    }
}

/// The PIN in the card.
final class DeskPINSamples: SampleSet {
    override var samples: [Sample] {
        func pin(_ id: String, _ step: PINStep, left: Int = 42, ends: [String]) -> Sample {
            sample(id, ends: ends) { DeskSample(DeskCardSamples.commit(), .pin(step), left: left, keyboard: true) }
        }
        return [
            pin("pin.first", .first, ends: ["then you touch it", "Return unlocks. Esc denies"]),
            pin("pin.reload", .reload, left: 31, ends: ["can have forgotten its PIN"]),
            pin("pin.wrong", .wrong, ends: ["locks after 3 wrong PINs"]),
            sample("pin.danger", ends: ["on your iPhone too"]) {
                DeskSample(R.commit("Agent Sign release: 1.4.0"), .pin(.first), left: 42, keyboard: true)
            },
            pin("pin.blocked", .blocked, left: 29, ends: ["yk-load"]),
        ]
    }
}

/// The small panel after Approve, and what can go wrong on a Mac.
final class DeskPhaseSamples: SampleSet {
    override var samples: [Sample] {
        let login = { @MainActor in R.login() }, commit = DeskCardSamples.commit
        func failed(_ id: String, _ why: SignTrouble, with: RequestPhase.Waiting = .yubiKey, ends: [String]) -> Sample {
            sample(id, ends: ends) { DeskSample(commit(), .signFailed(why), left: 28, with: with) }
        }
        return [
            sample("phase.waiting.yubikey", ends: ["21 s left"]) { DeskSample(login(), .waitingForOwner(.yubiKey), left: 21) },
            sample("phase.waiting.touchid", ends: ["34 s left"]) { DeskSample(login(), .waitingForOwner(.biometry), left: 34) },
            sample("phase.waiting.password", ends: ["34 s left"]) { DeskSample(commit(), .waitingForOwner(.password), left: 34) },
            sample("phase.failed.notouch", ends: ["18 s left"]) { DeskSample(login(), .signFailed(.noTouch), left: 18) },
            failed("phase.failed.macunavailable", .macUnavailable, with: .biometry, ends: ["open its lid"]),
            failed("phase.failed.agent", .agentUnreachable, ends: ["run yk-load"]),
            failed("phase.failed.library", .noLibrary(path: "/usr/local/lib/libykcs11.dylib"), ends: ["libykcs11"]),
        ]
    }
}

/// The card on a desktop with other windows, with a shadow as the system draws it.
private struct Scene<Card: View>: View {
    let isTerminal: Bool
    @ViewBuilder let card: Card

    private var text: String {
        isTerminal ? "ops@build-vm:~/widgets$ git commit -S\nOn branch fix/timer\nChanges to be committed:\n        modified:   timer.go\n"
            + (0..<28).map { "09:40:\(10 + $0) build-vm widgets[812]: tick" }.joined(separator: "\n")
            : "# Release checklist\n\n1. Read the change log\n2. Run the tests on both systems\n3. Tag the version\n\nThe pod timer used wall time. When the\nclock moved, every pod restarted.\n\n"
            + (0..<22).map { "| worker \($0) |  \(40 + $0) |" }.joined(separator: "\n")
    }

    var body: some View {
        ZStack(alignment: .top) {
            (isTerminal ? Color(white: 0.13) : Color(white: 0.8))
            Text(verbatim: text).font(.system(size: 12, design: .monospaced)).foregroundStyle(isTerminal ? Color(white: 0.75) : Color(white: 0.2))
                .padding(16).frame(width: 760, height: 660, alignment: .topLeading)
                .background(isTerminal ? Color(white: 0.06) : .white, in: RoundedRectangle(cornerRadius: 10)).padding(.top, 20)
            card.shadow(color: .black.opacity(0.35), radius: 24, y: 12).padding(.top, 50)
        }
        .frame(width: 820, height: 700).clipped()
    }
}

// MARK: - The real panel on the screen

/// Runs a request through the real approver, with the real clock, keys and mouse. For the gallery and
/// its scripts. The answer goes to `say`, and nothing is signed.
@MainActor
public enum DeskLiveCard {
    public static let ids = ["desk.card.clicked", "desk.card.scene.light", "card.access.desk", "pin.first", "stress.all", "refused.revoked", "refused.noyubikey"]

    static func card(_ id: String) -> DeskCard? {
        let s: DeskSample
        switch id {
        case "desk.card.clicked": s = DeskSample(DeskCardSamples.commit())
        case "desk.card.scene.light": s = DeskSample(LoginCardSamples.unknown())
        case "card.access.desk": s = DeskSample(DeskCardSamples.access())
        case "pin.first": s = DeskSample(DeskCardSamples.commit(), .pin(.first))
        case "stress.all": s = DeskSample(LoginCardSamples.unknown(user: "deploy to web-01", forwarded: true, service: "ssh-other"))
        case "refused.revoked": s = DeskSample(DeskCardSamples.revoked(), .refused)
        case "refused.noyubikey": s = DeskSample(DeskCardSamples.commit(), .noYubiKey(key: "yk-git"))
        default: return nil
        }
        var c = s.card
        c.trust = c.trust == nil ? nil : { _ in R.login("db-02") }
        return c
    }

    /// False: there is no such card.
    public static func show(_ id: String, seconds: TimeInterval, say: @escaping @Sendable (String) -> Void) -> Bool {
        guard var c = card(id) else { return false }
        c.deadline = Date().addingTimeInterval(seconds)
        nonisolated(unsafe) let card = c
        let approver = PanelApprover()
        Thread.detachNewThread {
            say("up")
            let a = approver.ask(card)
            say("answer \(a)")
            var next = card
            next.phase = a == .denied ? .denied : a == .timedOut ? .timeUp(gaveUp: true) : .waitingForOwner(.yubiKey)
            nonisolated(unsafe) let small = next
            approver.show(small) { say("pressed \($0.rawValue)") }
        }
        return true
    }
}
#endif
