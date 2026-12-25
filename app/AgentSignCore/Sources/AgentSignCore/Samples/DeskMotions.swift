#if DEBUG && os(macOS)
import SwiftUI

/// The changes of the desk card, with its real panel, controller and clock. The panel is beside the screen.
/// The steps of the relay and of the key are invented, and each one has its mark.
@MainActor
private final class Stage {
    private let approver: PanelApprover
    private let run: MotionRun
    private var card: DeskCard

    init(_ run: MotionRun, _ review: Review, _ phase: RequestPhase = .notReady) {
        self.run = run
        let own = UserDefaults(suiteName: "agent-sign-desk-motion-\(getpid())")!
        own.set(false, forKey: Theme.showDetailsKey)
        approver = PanelApprover(hooks: .init(), screen: CGRect(x: -20_000, y: -20_000, width: 1440, height: 875), defaults: own)
        card = Self.card(review, phase)
        run.end = { [approver] in approver.close() }
    }

    private static func card(_ review: Review, _ phase: RequestPhase) -> DeskCard {
        var c = DeskSample(review, phase).card
        c.deadline = Date().addingTimeInterval(48)
        return c
    }

    /// Asks, as DeskSigner does from its own thread.
    func ask(_ answered: @escaping @MainActor (DeskAnswer) -> Void = { _ in }) {
        nonisolated(unsafe) let card = card
        let approver = approver, run = run
        Thread.detachNewThread {
            let a = approver.ask(card)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    run.mark("answer \(a)")
                    answered(a)
                }
            }
        }
    }

    func askAgain(_ phase: RequestPhase) {
        card.phase = phase
        run.mark(Self.name(phase))
        ask()
    }

    func show(_ phase: RequestPhase) {
        card.phase = phase
        run.mark(Self.name(phase))
        approver.show(card) { _ in }
    }

    /// Another request, while the end of this one shows.
    func next(_ review: Review) {
        card = Self.card(review, .notReady)
        card.request.id = "next"
        run.mark("next request")
        ask()
    }

    private static func name(_ p: RequestPhase) -> String { "\(p)".split(separator: "(")[0].description }

    func others(_ n: Int) { approver.othersWait(n) }
}

final class DeskMotions: SampleSet {
    override var motions: [Motion] {
        func desk(_ id: String, wait: TimeInterval = 1.6, seconds: TimeInterval = 0.6, _ review: @escaping @MainActor () -> Review = { DeskCardSamples.commit() },
                  _ set: @escaping @MainActor (Stage, MotionRun) -> Void) -> Motion {
            Motion(id, wait: wait, seconds: seconds) { run in
                let _ = set(Stage(run, review()), run)
                EmptyView()
            }
        }
        return [
            desk("motion.appear", wait: 0.6, seconds: 0.9) { s, run in run.play = { s.ask() } },
            desk("motion.arm", wait: 0.2, seconds: 1.5) { s, run in run.play = { s.ask() } },
            desk("motion.details", seconds: 1.2) { s, run in
                s.ask()
                run.play = {
                    run.press("card.details")
                    run.after(0.6) { run.press("card.details") }
                }
            },
            desk("motion.picktime", seconds: 1, DeskCardSamples.access) { s, run in
                s.ask()
                run.play = {
                    run.press("card.time.3600")
                    run.after(0.5) { run.press("card.time.28800") }
                }
            },
            desk("motion.approve", seconds: 1.4) { s, run in
                s.ask { _ in s.show(.waitingForOwner(.yubiKey)) }
                run.after(1.3) { run.press("card.approve") }
                run.play = {
                    s.show(.sending(.approve))
                    run.after(0.4) { s.show(.approved) }
                }
            },
            desk("motion.deny", seconds: 0.9) { s, run in
                s.ask { _ in
                    s.show(.sending(.deny))
                    run.after(0.35) { s.show(.denied) }
                }
                run.play = { run.press("card.deny") }
            },
            desk("motion.error") { s, run in
                s.ask { _ in s.show(.waitingForOwner(.yubiKey)) }
                run.after(1.3) { run.press("card.approve") }
                run.play = { s.show(.signFailed(.agentUnreachable)) }
            },
            desk("motion.swap", seconds: 1.8) { s, run in
                s.ask { _ in s.show(.waitingForOwner(.yubiKey)) }
                run.after(1.3) { run.press("card.approve") }
                run.play = {
                    s.show(.approved)
                    s.next(R.login())
                }
            },
            desk("motion.newrequest", seconds: 0.4) { s, run in
                s.ask()
                run.play = { s.others(1) }
            },
            desk("motion.pin") { s, run in
                s.ask { _ in s.askAgain(.pin(.first)) }
                run.play = { run.press("card.approve") }
            },
            desk("motion.smallpanel") { s, run in
                s.ask { _ in s.show(.waitingForOwner(.yubiKey)) }
                run.play = { run.press("card.approve") }
            },
        ]
    }
}

private typealias R = SampleRequest
#endif
