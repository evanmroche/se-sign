#if os(macOS)
import AppKit
import SwiftUI

/// The state of the desk card between DeskSigner and the panel: what shows, when the owner may answer,
/// and what each key and click does. It signs nothing and asks no relay.
@MainActor
final class DeskCardController: ObservableObject {
    /// The clock, and the last press of a key or a mouse button in any app. All in seconds of one clock.
    struct Senses {
        var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
        var date: () -> Date = { Date() }
        /// This gives only a time, not which key. So it needs no permission.
        var lastKey: () -> TimeInterval = { Senses.last([.keyDown]) }
        var lastClick: () -> TimeInterval = { Senses.last([.leftMouseDown, .rightMouseDown]) }

        private static func last(_ types: [CGEventType]) -> TimeInterval {
            let ages = types.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
            return ProcessInfo.processInfo.systemUptime - (ages.min() ?? .infinity)
        }
    }

    enum Key: Equatable { case tab(back: Bool), left, right, space, enter, escape, other }

    /// How often the panel calls `tick` while a card is up.
    static let beat: TimeInterval = 0.1

    @Published private(set) var model: CardModel
    /// The control that has the keyboard. The field of the PIN has its own.
    @Published private(set) var focus: CardControl?
    @Published private(set) var pinHasFocus = false
    @Published var pin = ""

    // What only the panel can do.
    var onAnswer: (DeskAnswer) -> Void = { _ in }
    var onClose: () -> Void = {}
    /// Asks for the keyboard, or gives it back.
    var onKeyboard: (Bool) -> Void = { _ in }
    var onTrust: () -> Void = {}
    var onOpenApp: () -> Void = {}
    /// The page where the owner adds a fingerprint.
    var onOpenSettings: () -> Void = { NSWorkspace.shared.open(DeskCardController.touchIDSettings) }
    static let touchIDSettings = URL(string: "x-apple.systempreferences:com.apple.Touch-ID-Settings.extension")!
    var onUnexpected: () -> Void = {}

    private(set) var card: DeskCard
    private(set) var state: CardState
    private var ready: DeskReady
    private let senses: Senses
    private let defaults: UserDefaults
    /// A question is open: DeskSigner waits for the answer.
    private(set) var isAsking = false
    /// The buttons of a phase after the answer.
    private var onPress: (CardModel.Button.Action) -> Void = { _ in }
    private var phaseSince: TimeInterval
    /// If the click that goes on now may answer. nil: no click, so a button was pressed by a reader.
    private var clickMayAnswer: Bool?
    /// A control of the card took the click that goes on now.
    private var clickWasUsed = false
    private var lastOwnClick = -TimeInterval.infinity
    private var sheetIsOpen = false
    /// The next card takes the place of this one at its end, so this one does not go first.
    var waitsForNext = false

    init(_ card: DeskCard, senses: Senses = Senses(), defaults: UserDefaults = .standard) {
        self.card = card
        self.senses = senses
        self.defaults = defaults
        let now = senses.now()
        ready = DeskReady(shownAt: now)
        phaseSince = now
        var s = CardState(phase: card.phase, timeLeft: 0, now: senses.date())
        s.choices.showDetails = defaults.bool(forKey: Theme.showDetailsKey)
        s.canClose = true
        state = s
        model = CardModel(card.review, relay: card.relay, state: s, words: .mac)
        update()
    }

    var requestID: String { card.request.id }
    var isSmall: Bool { state.phase.usesSmallPanel }
    var hasPINField: Bool { if case .pin(let s) = card.phase { return s.hasField } else { return false } }
    /// The field takes text only when an answer counts.
    var pinWorks: Bool { isAsking && ready.isReady && !sheetIsOpen }
    var title: String { "Approval: \(model.oneLine)" }

    // MARK: From DeskSigner

    /// Opens a question. The wait starts again, because the card says something else now.
    func ask(_ new: DeskCard) {
        take(new)
        isAsking = true
        onPress = { _ in }
        pin = ""
        ready.restart(senses.now())
        look()
        update()
        if state.hasKeyboard { focusFirst() }
    }

    /// How it goes after the answer.
    func show(_ new: DeskCard, press: @escaping (CardModel.Button.Action) -> Void) {
        take(new)
        isAsking = false
        onPress = press
        update()
    }

    private func take(_ new: DeskCard) {
        if new.phase != card.phase { phaseSince = senses.now() }
        card = new
    }

    /// The question ended with no answer. The panel stays as it is.
    func stopAsking() {
        isAsking = false
        update()
    }

    var othersWait: Int {
        get { state.waiting }
        set { state.waiting = newValue; draw() }
    }

    /// How long this card still has the screen when another request wants it. An open question keeps it.
    var freeIn: TimeInterval {
        let time = senses.now() - phaseSince
        return max(0, (state.phase.isEnd ? min(model.footer.closesAfter ?? 4, 4) : 3) - time)
    }

    // MARK: Time

    /// Ten times a second while the panel is up.
    func tick() {
        look()
        update()
        if state.phase.isEnd, !waitsForNext, let s = model.footer.closesAfter, senses.now() - phaseSince >= s { onClose() }
    }

    /// Reads the last press in any app.
    private func look() {
        guard isAsking else { return }
        let now = senses.now()
        // With the keyboard here, each key comes to `key`.
        if !state.hasKeyboard || !ready.isReady { ready.look(now, press: senses.lastKey()) }
        let click = senses.lastClick()
        ready.look(now, press: click, onCard: abs(click - lastOwnClick) < 0.05)
    }

    private func update() {
        let now = senses.now()
        var s = state
        s.phase = card.phase == .notReady && ready.approveIsReady(now) ? .ready : card.phase
        s.holds = (isAsking && !ready.isReady) || sheetIsOpen || (!isAsking && card.phase.asks)
        s.denyWorks = isAsking && ready.isReady
        s.typing = isAsking && ready.isTyping(now)
        s.now = senses.date()
        s.timeLeft = max(0, Int(card.deadline.timeIntervalSince(s.now).rounded(.up)))
        s.signsWith = card.signsWith
        s.notSigned = card.notSigned
        s.deniedMinutesAgo = card.deniedMinutesAgo
        s.requestNumber = card.requestNumber
        s.accessUntil = card.accessUntil
        s.signedID = card.signedID
        s.voiceOver = NSWorkspace.shared.isVoiceOverEnabled
        // The end of access is a time of day, so it needs no new card each second.
        s.now = Date(timeIntervalSince1970: (s.now.timeIntervalSince1970 / 60).rounded(.down) * 60)
        if s != state { state = s }
        draw()
    }

    private func draw() {
        let new = CardModel(card.review, relay: card.relay, state: state, words: .mac)
        if new != model { model = new }
        // Never on a control that went away. A button that waits keeps it.
        if let f = focus, state.hasKeyboard, !stops.contains(f), !isWaitingButton(f) { focusFirst() }
    }

    private func isWaitingButton(_ c: CardControl) -> Bool {
        if case .button(let a) = c { return model.footer.buttons.contains { $0.action == a } }
        return false
    }

    // MARK: Answers

    private func answer(_ a: DeskAnswer) {
        guard isAsking else { return }
        isAsking = false
        update()
        onAnswer(a)
    }

    /// If the press that goes on now may answer the card.
    private func mayAnswer(byKey: Bool) -> Bool {
        guard isAsking, !sheetIsOpen else { return false }
        if byKey { return ready.mayAnswer(senses.now(), byKey: true) }
        // A reader presses the button itself, so nobody aimed at another app.
        return clickMayAnswer ?? ready.isReady
    }

    /// A button of the card, from a click, a key, or a reader.
    func press(_ action: CardModel.Button.Action, byKey: Bool = false) {
        guard model.footer.buttons.contains(where: { $0.action == action && $0.isReady }) else { return }
        switch action {
        case .close: onClose()
        case .cancel, .checkAgain, .denyAgain: onPress(action)
        case .openApp: onOpenApp()
        case .openSettings: onOpenSettings()
        case .copyPath: if case .signFailed(.noLibrary(let path)) = card.phase { Clipboard.copy(path) }
        case .deny, .approve, .tryAgain, .unlock:
            guard mayAnswer(byKey: byKey) else { return update() }
            switch action {
            case .deny: answer(.denied)
            case .unlock: unlock()
            // It signs too, so it needs what Approve needs: each switch, and each text read.
            default: if approveWorks { answer(.approved) }
            }
        }
    }

    private var approveWorks: Bool {
        var s = state
        s.phase = .ready
        s.holds = false
        return CardModel(card.review, relay: card.relay, state: s, words: .mac).approve?.isReady == true && ready.approveIsReady(senses.now())
    }

    private func unlock() {
        // Text that cannot be a PIN must not cost one of the YubiKey's 3 tries. DeskSigner says so.
        guard !pin.isEmpty else { return }
        let text = pin
        pin = ""
        answer(.pin(text))
    }

    var picked: Int? { state.choices.time }

    var actions: CardActions {
        CardActions(
            press: { [weak self] a in self?.use { $0.press(a) } },
            pick: { [weak self] s in self?.use { $0.pick(s) } },
            set: { [weak self] danger, on in self?.use { $0.edit { $0.set(danger, on) } } },
            showDetails: { [weak self] on in self?.use { $0.showDetails(on) } },
            openSubject: { [weak self] in self?.use { $0.edit { $0.subjectOpened = true } } },
            open: { [weak self] fold in self?.use { $0.edit { $0.opened.insert(fold) } } },
            trust: { [weak self] in self?.use { $0.openTrust() } },
            unexpected: { [weak self] in self?.use { $0.onUnexpected() } },
            warningsSeen: { [weak self] seen in self?.edit { $0.warningsSeen = seen } })
    }

    /// A control of the card does something, so it took the click.
    private func use(_ work: (DeskCardController) -> Void) {
        clickWasUsed = true
        work(self)
    }

    private func showDetails(_ on: Bool) {
        defaults.set(on, forKey: Theme.showDetailsKey)
        edit { $0.showDetails = on }
    }

    private func edit(_ change: (inout CardChoices) -> Void) {
        change(&state.choices)
        draw()
    }

    private func pick(_ seconds: Int) {
        guard card.review.time(picked: state.choices.time) != seconds else { return }
        ready.pickedATime(senses.now())
        edit { $0.pick(seconds) }
        update()
    }

    // MARK: Trust

    private func openTrust() {
        guard isAsking, card.trust != nil else { return }
        onTrust()
    }

    /// The sheet lies over the card, so the card takes no answer.
    func sheet(isOpen: Bool) {
        sheetIsOpen = isOpen
        if !isOpen { ready.restart(senses.now()) }
        update()
    }

    /// The owner trusted the host key, and the request was checked again. That never approves.
    func trusted(_ new: Review) {
        guard isAsking else { return }
        if card.review.unknownHostKey != nil, new.unknownHostKey == nil { state.trustedNow = true }
        card.review = new
        ready.restart(senses.now())
        update()
    }

    // MARK: Mouse

    /// Before the view gets the click. What counts is the state just before it.
    func mouseDown(at time: TimeInterval) {
        clickWasUsed = false
        // The mouse itself was pressed just now. Only the keys say something new.
        if isAsking, !state.hasKeyboard { ready.look(senses.now(), press: senses.lastKey()) }
        clickMayAnswer = isAsking && ready.mayAnswer(senses.now(), byKey: false)
        lastOwnClick = time
        if isAsking { ready.look(lastOwnClick, press: lastOwnClick, onCard: true) }
    }

    /// After the view got the end of the click. A click that no control took, also none that is off,
    /// gives the card the keyboard. `isClick`: the mouse did not move the panel.
    func mouseUp(isClick: Bool = false) {
        clickMayAnswer = nil
        if isClick, !clickWasUsed { clickedCard() }
        update()
    }

    /// A click on the card, and on no control. It gives the card the keyboard.
    func clickedCard() { if isAsking, !isSmall, !sheetIsOpen { onKeyboard(true) } }

    /// "Show request": the same, from the menu or the shortcut.
    func showRequest() {
        guard isAsking, !isSmall, !sheetIsOpen else { return }
        ready.look(senses.now(), press: senses.now())
        onKeyboard(true)
    }

    // MARK: Keyboard

    /// The panel has the keyboard now, or lost it.
    func keyboard(_ has: Bool) {
        guard has != state.hasKeyboard else { return }
        state.hasKeyboard = has
        if has {
            ready.gotTheKeyboard(senses.now())
            focusFirst()
        } else {
            focus = nil
            pinHasFocus = false
        }
        update()
    }

    /// Never on Approve, and never on a switch.
    private func focusFirst() {
        pinHasFocus = hasPINField
        focus = hasPINField ? nil : .button(model.footer.buttons.contains { $0.action == .deny } ? .deny : .close)
    }

    /// Every control that Tab reaches, after the field of the PIN.
    private var stops: [CardControl] { model.controls }

    func key(_ k: Key, isRepeat: Bool = false) {
        guard state.hasKeyboard else { return }
        switch k {
        case .tab(let back): move(back ? -1 : 1)
        case .left: if case .time? = focus { move(-1, onlyTimes: true) }
        case .right: if case .time? = focus { move(1, onlyTimes: true) }
        // A key that is held down can come from before.
        case _ where isRepeat: break
        case .space:
            guard let focus else { return }
            if case .button(let a) = focus { press(a, byKey: true) } else { actions.activate(focus, on: model) }
        case .enter: if let a = model.footer.returnKey { press(a, byKey: true) }
        case .escape: press(.deny, byKey: true)
        // Text for another app.
        case .other: if !pinHasFocus { ready.look(senses.now(), press: senses.now()) }
        }
        update()
    }

    private func move(_ step: Int, onlyTimes: Bool = false) {
        var all: [CardControl?] = stops
        if onlyTimes { all = all.filter { if case .time? = $0 { return true } else { return false } } }
        // The field stands first.
        if hasPINField, !onlyTimes { all.insert(nil, at: 0) }
        guard !all.isEmpty else { return }
        let i = all.firstIndex { $0 == focus }
        let next = i.map { ($0 + step + all.count) % all.count } ?? (step > 0 ? 0 : all.count - 1)
        if onlyTimes, let i, abs(next - i) > 1 { return }
        focus = all[next]
        pinHasFocus = hasPINField && focus == nil
    }
}

private extension RequestPhase {
    /// The card asks the owner something in this phase.
    var asks: Bool {
        switch self {
        case .notReady, .ready, .refused, .changed, .signFailed, .pin, .noYubiKey: return true
        default: return false
        }
    }
}
#endif
