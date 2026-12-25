#if DEBUG && targetEnvironment(simulator)
import AgentSignCore
import SwiftUI

/// The changes of the card in its sheet, of the notification card, and of the pages.
final class PhoneMotions: SampleSet {
    private typealias C = MotionController

    override var motions: [Motion] {
        /// The card in the sheet of the app.
        func card(_ id: String, _ kind: SampleController.Kind = .commit, _ end: C.End = .approves, seconds: TimeInterval = 0.6, _ play: @escaping @MainActor (MotionRun) -> Void) -> Motion {
            Motion(id, wait: 3, seconds: seconds) { run in
                let _ = run.play = { play(run) }
                CardOverHome(run: run, controller: C.make(kind, run, end), isOpen: true)
            }
        }
        return [
            Motion("motion.appear", seconds: 1.6) { run in CardOverHome(run: run, controller: C.make(.commit, run), isOpen: false) },
            Motion("motion.arm", seconds: 1.8) { run in CardOverHome(run: run, controller: C.make(.commit, run), isOpen: false) },
            card("motion.details", seconds: 1.4) { run in
                run.press("card.details")
                run.after(0.8) { run.press("card.details") }
            },
            card("motion.picktime", .access, seconds: 1) { run in
                run.press("card.time.3600")
                run.after(0.5) { run.press("card.time.28800") }
            },
            card("motion.approve", seconds: 2.2) { $0.press("card.approve") },
            card("motion.deny", .commit, .denies, seconds: 1.3) { $0.press("card.deny") },
            card("motion.error", .commit, .refuses, seconds: 1.8) { $0.press("card.approve") },
            Motion("motion.swap", wait: 3, seconds: 3) { run in
                let cards = C.cards(run).0
                let _ = run.play = { run.press("card.approve") }
                NotificationFrame(cards: cards)
            },
            Motion("motion.newrequest", wait: 3, seconds: 0.5) { run in
                let (cards, addSecond) = C.cards(run, second: false)
                let _ = run.play = addSecond
                NotificationFrame(cards: cards)
            },
            Motion("motion.step") { run in SetupChange(run: run) },
            Motion("motion.copy", seconds: 1.9) { run in
                let _ = run.play = { run.press("Copy") }
                CommandRow("sudo agent-sign pair").padding().frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.background)
            },
        ]
    }
}

private struct CardOverHome: View {
    let run: MotionRun
    let controller: RequestController
    @State var isOpen: Bool
    @StateObject private var model = AppModel()

    var body: some View {
        NavigationStack { HomePage(home: SampleHome.home { $0.waiting = [SampleHome.requests[1]] }) }.tint(Theme.Ink.link)
            .sheet(isPresented: $isOpen) { RequestSheet(controller: controller).environmentObject(model) }
            .onAppear { if !isOpen { run.play = { isOpen = true } } }
    }
}

/// The room that iOS gives the card of a notification: as wide as the banner, and as high as the card asks.
private struct NotificationFrame: View {
    @ObservedObject var cards: NotificationCards
    @State private var height: CGFloat = 400

    var body: some View {
        NotificationCard(cards, space: 600, open: { _ in }, onHeight: { height = $0 })
            .frame(width: 361, height: height, alignment: .top)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.top, 80)
            .background(Theme.Fill.neutral)
    }
}

/// The keys are made, so the next step comes.
private struct SetupChange: View {
    let run: MotionRun
    @State private var hasKeys = false

    var body: some View {
        let home = SampleHome.home {
            $0.setupState = SetupState(isOpen: true)
            $0.relays = []
            if !hasKeys { $0.keys = PhoneKeys() }
        }
        NavigationStack { SetupPage(setup: home.setup!, relays: home.relays, hasDemo: true) }.tint(Theme.Ink.link)
            .onAppear { run.play = { hasKeys = true } }
    }
}
#endif
