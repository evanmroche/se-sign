#if os(macOS)
import AppKit
import SwiftUI
import XCTest
@testable import AgentSignCore

/// When the desk card may be answered, with a clock and an owner that the test moves.
final class DeskReadyTests: XCTestCase {
    /// Ready at `now`, on a card that came up at 0 with one press at `press`.
    private func ready(at now: TimeInterval, press: TimeInterval = -10) -> Bool {
        var r = DeskReady(shownAt: 0)
        r.look(now, press: press)
        return r.isReady
    }

    func testOneSecondOnTheScreen() {
        XCTAssertFalse(ready(at: 0.9))
        XCTAssertTrue(ready(at: 1))
        XCTAssertTrue(ready(at: 1.1))
    }

    func testHalfASecondWithNoPress() {
        for now in [1.0, 1.1, 3] {
            XCTAssertFalse(ready(at: now, press: now))
            XCTAssertFalse(ready(at: now, press: now - 0.4))
            XCTAssertTrue(ready(at: now, press: now - 0.5))
        }
        XCTAssertFalse(ready(at: 0.9, press: 0.4), "quiet, and too early")
    }

    /// Each press moves the moment, and only new content starts the second again.
    func testAPressWhileItWaits() {
        var r = DeskReady(shownAt: 0)
        for t in stride(from: 0.1, through: 2, by: 0.1) {
            r.look(t, press: t)
            XCTAssertFalse(r.isReady, "\(t)")
        }
        r.look(2.4, press: 2)
        XCTAssertFalse(r.isReady)
        r.look(2.5, press: 2)
        XCTAssertTrue(r.isReady)
        r.restart(3)
        r.look(3.9, press: 2)
        XCTAssertFalse(r.isReady)
        r.look(4, press: 2)
        XCTAssertTrue(r.isReady)
    }

    /// The buttons do not flicker, and still no key or click that belongs to the typing counts.
    func testTypingAfterItIsReady() {
        var r = DeskReady(shownAt: 0)
        r.look(1, press: -10)
        r.look(2, press: 2)
        XCTAssertTrue(r.isReady)
        XCTAssertFalse(r.mayAnswer(2.4, byKey: false))
        XCTAssertFalse(r.isReady, "now it waits again")
        r.look(2.5, press: 2)
        XCTAssertTrue(r.mayAnswer(2.5, byKey: false))
    }

    func testAClickOnTheCardDoesNotDisturbTheButtons() {
        var r = DeskReady(shownAt: 0)
        r.look(1, press: -10)
        r.look(2, press: 2, onCard: true)
        r.gotTheKeyboard(2)
        XCTAssertTrue(r.mayAnswer(2.1, byKey: false))
        XCTAssertFalse(r.mayAnswer(2.4, byKey: true), "Return and Esc wait")
        XCTAssertTrue(r.isReady)
        XCTAssertTrue(r.mayAnswer(2.5, byKey: true))
        // Before it is ready, each click counts.
        r = DeskReady(shownAt: 0)
        r.look(0.9, press: 0.9, onCard: true)
        r.look(1.1, press: 0.9, onCard: true)
        XCTAssertFalse(r.isReady)
    }

    func testAnotherTimeHoldsOnlyApprove() {
        var r = DeskReady(shownAt: 0)
        r.look(1, press: -10)
        r.pickedATime(2)
        XCTAssertFalse(r.approveIsReady(2.9))
        XCTAssertTrue(r.mayAnswer(2.9, byKey: false))
        XCTAssertTrue(r.approveIsReady(3))
    }

    func testStopTyping() {
        var r = DeskReady(shownAt: 0)
        r.look(4.9, press: 4.9)
        XCTAssertFalse(r.isTyping(4.9))
        r.look(5, press: 5)
        XCTAssertTrue(r.isTyping(5))
        r.look(5.5, press: 5)
        XCTAssertFalse(r.isTyping(5.5))
    }
}

final class DeskPlaceTests: XCTestCase {
    private let screen = CGRect(x: 0, y: 70, width: 1280, height: 620)

    func testANewCard() {
        let f = DeskPlace.frame(CGSize(width: 460, height: 300), now: nil, screen: screen)
        XCTAssertEqual(f.midX, 640)
        XCTAssertEqual(f.maxY, 690 - 620 * 0.12, accuracy: 1)
    }

    /// It grows downward, and never out of the screen.
    func testGrowing() {
        let first = DeskPlace.frame(CGSize(width: 460, height: 300), now: nil, screen: screen)
        let more = DeskPlace.frame(CGSize(width: 460, height: 400), now: first, screen: screen)
        XCTAssertEqual(more.maxY, first.maxY)
        let most = DeskPlace.frame(CGSize(width: 460, height: DeskPlace.space(screen)), now: more, screen: screen)
        XCTAssertTrue(screen.contains(most), "\(most)")
        let small = DeskPlace.frame(CGSize(width: 360, height: 180), now: first, screen: screen)
        XCTAssertEqual([small.maxY, small.midX], [first.maxY, first.midX])
    }

    func testItStaysWhereTheOwnerPutIt() {
        let moved = CGRect(x: 20, y: 300, width: 460, height: 300)
        XCTAssertEqual(DeskPlace.frame(CGSize(width: 460, height: 340), now: moved, screen: screen), CGRect(x: 20, y: 260, width: 460, height: 340))
    }
}

/// What each key and click does, on the real card.
@MainActor
final class DeskCardControllerTests: XCTestCase {
    private var now: TimeInterval = 100
    private var lastKey: TimeInterval = 0, lastClick: TimeInterval = 0
    private var answers: [DeskAnswer] = []
    private var wantedKeyboard: [Bool] = []
    private var defaults = UserDefaults(suiteName: "desk-panel-tests")!

    override func setUp() async throws { defaults.removePersistentDomain(forName: "desk-panel-tests") }

    private func commit() -> Review { DeskSampleRequest.make().review }

    /// 5 times on one card, as `yk-ca` gives them.
    private func access() -> Review {
        var v = Review(method: "yk-ca", status: .approvable, kindLabel: "", icon: "", verb: "", title: "", rows: [], body: [], unknownHostKey: nil, relayName: "vm")
        v.kind = .access
        v.facts = .access(AccessFacts(fingerprint: "SHA256:abc", principal: "vm"))
        v.durations = SSHCertCheck(keyName: "yk-ca").durations
        return v
    }

    private func login(_ host: LoginFacts.Host = .unknown) -> Review {
        var v = commit()
        v.kind = .login
        v.unknownHostKey = host == .unknown ? "SHA256:abc" : nil
        v.facts = .login(LoginFacts(host: host, fingerprint: "SHA256:abc", account: "root", extra: nil, service: "ssh-connection", isCertificate: false,
                                    namesHostKey: true, forwarded: false, pin: nil))
        return v
    }

    private func card(_ v: Review, _ phase: RequestPhase = .notReady) -> DeskCard {
        DeskCard(request: DeskSampleRequest.make().request, review: v, relay: "vm", phase: phase, deadline: Date(timeIntervalSince1970: 1060))
    }

    private func make(_ v: Review, _ phase: RequestPhase = .notReady, ready: Bool = true, keyboard: Bool = false) -> DeskCardController {
        (now, lastKey, lastClick, answers, wantedKeyboard) = (100, 0, 0, [], [])
        let c = DeskCardController(card(v, phase), senses: .init(now: { self.now }, date: { Date(timeIntervalSince1970: 1000) }, lastKey: { self.lastKey },
                                                                 lastClick: { self.lastClick }), defaults: defaults)
        c.onAnswer = { self.answers.append($0) }
        c.onKeyboard = { self.wantedKeyboard.append($0); c.keyboard($0) }
        c.ask(c.card)
        if ready { wait(c, 1) }
        if keyboard {
            c.clickedCard()
            wait(c, 0.5)
        }
        return c
    }

    private func wait(_ c: DeskCardController, _ s: TimeInterval) {
        for _ in 0..<Int((s * 10).rounded()) {
            now += 0.1
            c.tick()
        }
    }

    /// A click as the panel gives it. `hit`: what the view does with it.
    private func click(_ c: DeskCardController, _ hit: () -> Void) {
        lastClick = now
        c.mouseDown(at: now)
        hit()
        c.mouseUp()
    }

    // MARK: Clicks

    func testAClickOnAReadyButton() {
        for (action, answer) in [(CardModel.Button.Action.approve, DeskAnswer.approved), (.deny, .denied)] {
            let c = make(commit())
            click(c) { c.press(action) }
            XCTAssertEqual(answers, [answer])
            XCTAssertEqual(wantedKeyboard, [], "a button gives no keyboard")
            click(c) { c.press(.approve) }
            XCTAssertEqual(answers.count, 1, "one answer for one question")
        }
    }

    func testAClickOnAButtonThatIsNotReady() {
        let c = make(commit(), ready: false)
        wait(c, 0.9)
        click(c) { c.press(.approve) }
        click(c) { c.press(.deny) }
        XCTAssertEqual(answers, [])
        // The click was a press too, so the quiet time starts again.
        wait(c, 0.4)
        XCTAssertFalse(c.model.approve!.isReady)
        wait(c, 0.1)
        click(c) { c.press(.approve) }
        XCTAssertEqual(answers, [.approved])
    }

    /// The button was off when the mouse went down, and on when it came up.
    func testWhatCountsIsTheStateBeforeTheMouseWentDown() {
        let c = make(commit(), ready: false)
        wait(c, 0.9)
        c.mouseDown(at: now)
        wait(c, 1)
        c.press(.approve)
        XCTAssertEqual(answers, [])
    }

    func testAClickOnASwitchActsAtOnceAndHoldsNothing() {
        let c = make(login())
        XCTAssertFalse(c.model.approve!.isReady)
        click(c) { c.actions.set(.unknownHost, true) }
        XCTAssertTrue(c.model.approve!.isReady)
        now += 0.1
        click(c) { c.press(.approve) }
        XCTAssertEqual(answers, [.approved])
        XCTAssertEqual(wantedKeyboard, [])
    }

    func testAClickOnATimeHoldsApproveForASecond() {
        let c = make(access())
        XCTAssertEqual(c.model.times.first { $0.isPicked }?.seconds, SSHCertCheck.oneTime)
        click(c) { c.actions.pick(900) }
        XCTAssertFalse(c.model.approve!.isReady)
        XCTAssertTrue(c.model.footer.buttons.first { $0.action == .deny }!.isReady)
        wait(c, 0.9)
        click(c) { c.press(.approve) }
        XCTAssertEqual(answers, [])
        wait(c, 0.1)
        click(c) { c.press(.approve) }
        XCTAssertEqual(answers, [.approved])
        XCTAssertEqual(c.picked, 900)
    }

    func testAClickOnTheEmptyCardTakesTheKeyboard() {
        let c = make(commit())
        click(c) { c.clickedCard() }
        XCTAssertEqual(wantedKeyboard, [true])
        XCTAssertEqual(c.focus, .button(.deny))
        XCTAssertEqual(c.model.footer.keys, "Return approves. Esc denies.")
        now += 0.4
        c.key(.enter)
        c.key(.escape)
        XCTAssertEqual(answers, [], "the keys wait")
        // The buttons do not.
        click(c) { c.press(.approve) }
        XCTAssertEqual(answers, [.approved])
    }

    /// The owner types in another app, and clicks a button that looks ready.
    func testAClickInTheMiddleOfTyping() {
        let c = make(commit())
        now += 1
        lastKey = now - 0.2
        click(c) { c.press(.approve) }
        XCTAssertEqual(answers, [])
        XCTAssertFalse(c.model.approve!.isReady)
        wait(c, 0.5)
        XCTAssertTrue(c.model.approve!.isReady)
    }

    /// VoiceOver presses the button itself. Its own keys are no typing for another app.
    func testAReaderPressesTheButton() {
        let c = make(commit())
        lastKey = now
        c.press(.approve)
        XCTAssertEqual(answers, [.approved])
        let early = make(commit(), ready: false)
        early.press(.deny)
        XCTAssertEqual(answers, [])
    }

    // MARK: Keys

    func testNoKeyWithoutTheKeyboard() {
        let c = make(commit())
        for k in [DeskCardController.Key.enter, .escape, .space] { c.key(k) }
        XCTAssertEqual(answers, [])
        XCTAssertEqual(c.model.footer.keys, "Click the card to use Return and Esc.")
    }

    func testReturnAndEsc() {
        var c = make(commit(), keyboard: true)
        c.key(.enter, isRepeat: true)
        XCTAssertEqual(answers, [], "a key that is held down")
        c.key(.enter)
        XCTAssertEqual(answers, [.approved])
        c = make(commit(), keyboard: true)
        c.key(.escape)
        XCTAssertEqual(answers, [.denied])
    }

    /// Text that was meant for a terminal, with its Return.
    func testTypingIntoTheCard() {
        let c = make(commit(), keyboard: true)
        for _ in 0..<5 {
            c.key(.other)
            now += 0.1
        }
        c.key(.enter)
        c.key(.escape)
        XCTAssertEqual(answers, [])
    }

    func testReturnNeverApprovesACardWithASwitch() {
        let c = make(login(), keyboard: true)
        c.key(.enter)
        c.actions.set(.unknownHost, true)
        wait(c, 1)
        XCTAssertTrue(c.model.approve!.isReady)
        XCTAssertEqual(c.model.footer.keys, "Esc denies.")
        c.key(.enter)
        XCTAssertEqual(answers, [])
        c.key(.escape)
        XCTAssertEqual(answers, [.denied])
    }

    func testReturnDeniesARefusedCard() {
        var v = commit()
        v.refuse(.payloadMismatch)
        let c = make(v, .refused, ready: false)
        XCTAssertFalse(c.model.footer.buttons[0].isReady)
        c.clickedCard()
        wait(c, 0.9)
        c.key(.enter)
        XCTAssertEqual(answers, [])
        wait(c, 0.1)
        c.key(.enter)
        XCTAssertEqual(answers, [.denied])
    }

    /// Tab goes through every control in both directions, and Space presses the one with the ring.
    func testTab() {
        let c = make(login(), keyboard: true)
        var seen: [CardControl] = []
        for _ in c.model.controls { c.key(.tab(back: false)); seen.append(c.focus!) }
        XCTAssertEqual(Set(seen), Set(c.model.controls))
        XCTAssertTrue(seen.contains(.toggle(.unknownHost)) && seen.contains(.trust))
        XCTAssertEqual(c.focus, .button(.deny))
        while c.focus != .toggle(.unknownHost) { c.key(.tab(back: true)) }
        c.key(.space)
        XCTAssertTrue(c.state.choices.switches.contains(.unknownHost))
        while c.focus != .button(.approve) { c.key(.tab(back: false)) }
        c.key(.space)
        XCTAssertEqual(answers, [.approved])
    }

    func testTheArrowsMoveInTheTimes() {
        let c = make(access(), keyboard: true)
        c.key(.right)
        XCTAssertEqual(c.focus, .button(.deny), "not in the times")
        while c.focus != .time(SSHCertCheck.oneTime) { c.key(.tab(back: false)) }
        c.key(.left)
        XCTAssertEqual(c.focus, .time(SSHCertCheck.oneTime))
        c.key(.right)
        XCTAssertEqual(c.focus, .time(900))
        XCTAssertNil(c.picked, "only Space picks")
        c.key(.space)
        XCTAssertEqual(c.picked, 900)
    }

    func testShowRequest() {
        let c = make(commit())
        c.showRequest()
        XCTAssertEqual(wantedKeyboard, [true])
        XCTAssertEqual(answers, [])
        c.key(.enter)
        XCTAssertEqual(answers, [])
        wait(c, 0.5)
        c.key(.enter)
        XCTAssertEqual(answers, [.approved])
    }

    // MARK: PIN

    func testThePIN() {
        let c = make(commit(), .pin(.first), ready: false)
        XCTAssertFalse(c.pinWorks)
        XCTAssertNil(c.model.approve)
        wait(c, 1)
        XCTAssertTrue(c.pinWorks)
        c.clickedCard()
        XCTAssertTrue(c.pinHasFocus)
        XCTAssertNil(c.focus)
        wait(c, 0.5)
        c.key(.enter)
        XCTAssertEqual(answers, [], "an empty field")
        c.pin = "123456"
        // The digits themselves do not hold Return.
        c.key(.other)
        c.key(.enter)
        XCTAssertEqual(answers, [.pin("123456")])
        XCTAssertEqual(c.pin, "", "it stays in memory")
        c.ask(card(commit(), .pin(.wrong)))
        XCTAssertTrue(c.pinHasFocus)
        c.pin = "1234567"
        c.key(.enter)
        XCTAssertEqual(answers.count, 1, "the wait starts again")
        c.key(.tab(back: false))
        XCTAssertFalse(c.pinHasFocus)
    }

    func testNoFieldAfterTwoWrongPINs() {
        let c = make(commit(), .pin(.blocked), keyboard: true)
        XCTAssertFalse(c.hasPINField)
        XCTAssertEqual(c.model.footer.buttons.map(\.action), [.deny])
        c.key(.enter)
        XCTAssertEqual(answers, [])
        c.key(.escape)
        XCTAssertEqual(answers, [.denied])
    }

    // MARK: Phases

    func testTryAgainNeedsTheSwitch() {
        let c = make(login())
        c.ask(card(login(), .signFailed(.macUnavailable)))
        wait(c, 1)
        c.press(.tryAgain)
        XCTAssertEqual(answers, [])
        c.actions.set(.unknownHost, true)
        c.press(.tryAgain)
        XCTAssertEqual(answers, [.approved])
    }

    func testCancelGoesToDeskSigner() {
        let c = make(commit())
        c.press(.approve)
        var pressed: [CardModel.Button.Action] = []
        c.show(card(commit(), .waitingForOwner(.yubiKey))) { pressed.append($0) }
        XCTAssertTrue(c.isSmall)
        c.press(.cancel)
        XCTAssertEqual(pressed, [.cancel])
        c.press(.deny)
        XCTAssertEqual(answers, [.approved])
        // The full card comes back, and waits again.
        c.ask(card(commit()))
        XCTAssertFalse(c.isSmall)
        XCTAssertFalse(c.model.approve!.isReady)
    }

    func testAnEndClosesTheCard() {
        let c = make(commit())
        var closed = 0
        // The panel is away after that, and calls no more.
        c.onClose = { closed += 1 }
        c.show(card(commit(), .sending(.approve))) { _ in }
        wait(c, 5)
        XCTAssertEqual(closed, 0)
        XCTAssertEqual(c.freeIn, 0, "the next request need not wait for a slow relay")
        c.show(card(commit(), .approved)) { _ in }
        XCTAssertEqual(c.freeIn, 1.2, accuracy: 0.001)
        wait(c, 1.1)
        XCTAssertEqual(closed, 0)
        wait(c, 0.2)
        XCTAssertEqual(closed, 1)
        // This one stays until somebody closes it, or the next request needs the screen.
        c.show(card(commit(), .notConfirmed(timeOver: true))) { _ in }
        wait(c, 10)
        XCTAssertEqual(closed, 1)
        XCTAssertEqual(c.model.footer.buttons.map(\.action), [.close])
        c.press(.close)
        XCTAssertEqual(closed, 2)
    }

    func testTrust() throws {
        let c = make(login())
        var asks = card(login())
        asks.trust = { _ in self.login(.trusted("db-02")) }
        c.ask(asks)
        wait(c, 1)
        var opened = 0
        c.onTrust = { opened += 1; c.sheet(isOpen: true) }
        c.actions.trust()
        XCTAssertEqual(opened, 1)
        c.press(.deny)
        c.clickedCard()
        XCTAssertEqual(answers, [], "the card is under the sheet")
        XCTAssertEqual(wantedKeyboard, [])
        c.trusted(try asks.trust!("db-02"))
        c.sheet(isOpen: false)
        XCTAssertEqual(answers, [], "trust never approves")
        XCTAssertNil(c.model.trustLink)
        XCTAssertEqual(c.model.notices, [])
        XCTAssertFalse(c.model.approve!.isReady)
        wait(c, 1)
        c.press(.approve)
        XCTAssertEqual(answers, [.approved])
    }

    // MARK: The real panel

    /// The panel never takes the keyboard, the first click works, and the buttons fit a small screen.
    func testThePanelOnTheScreen() {
        let screen = CGRect(x: 0, y: 0, width: 1280, height: 620)
        var v = login()
        if case .login(var f)? = v.facts {
            (f.forwarded, f.service, f.account) = (true, "ssh-other", "deploy to web-01")
            v.facts = .login(f)
        }
        let c = make(v), w = DeskCardWindow(c, screen: screen)
        w.open()
        defer { w.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(w.panel.isVisible)
        XCTAssertFalse(w.panel.isKeyWindow)
        XCTAssertFalse(w.panel.canBecomeKey)
        XCTAssertTrue(screen.contains(w.panel.frame), "\(w.panel.frame)")
        XCTAssertEqual(w.panel.title, "Approval: \(c.model.oneLine)")
        // Deny is at the left in the footer: over the line for the keys.
        let y = Theme.Size.cardPadding + 15 + Theme.Space.s + Theme.Size.button / 2
        send(w.panel, .leftMouseDown, CGPoint(x: 120, y: y))
        send(w.panel, .leftMouseUp, CGPoint(x: 120, y: y))
        XCTAssertEqual(answers, [.denied])
        XCTAssertFalse(w.panel.isKeyWindow)
    }

    /// A click on a button that is off does not reach the card behind it.
    func testAClickOnAnOffButtonGivesNoKeyboard() {
        let c = make(commit(), ready: false), w = DeskCardWindow(c, screen: CGRect(x: 0, y: 0, width: 1280, height: 800))
        w.open()
        defer { w.close() }
        now += 0.2
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        wantedKeyboard = []
        c.onKeyboard = { self.wantedKeyboard.append($0) }
        let y = Theme.Size.cardPadding + 15 + Theme.Space.s + Theme.Size.button / 2
        for x in [120.0, 340] {
            send(w.panel, .leftMouseDown, CGPoint(x: x, y: y))
            send(w.panel, .leftMouseUp, CGPoint(x: x, y: y))
        }
        XCTAssertEqual(answers, [])
        XCTAssertEqual(wantedKeyboard, [])
        // The header is no control.
        let top = CGPoint(x: 200, y: w.panel.frame.height - 28)
        send(w.panel, .leftMouseDown, top)
        send(w.panel, .leftMouseUp, top)
        XCTAssertEqual(wantedKeyboard, [true])
    }

    /// The request ends under the sheet: the sheet stays, says so, and still saves the name.
    func testTheTrustSheetOutlivesTheCard() {
        let c = make(login())
        var trusted: [String] = [], asks = card(login())
        asks.trust = { trusted.append($0); return self.login(.trusted("db-02")) }
        c.ask(asks)
        weak var sheet: DeskNSPanel?
        do {
            let w = DeskCardWindow(c, screen: CGRect(x: 0, y: 0, width: 1280, height: 800))
            w.open()
            c.actions.trust()
            sheet = w.trustPanel
            c.show(card(login(), .expired)) { _ in }
            w.close()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertEqual(sheet?.isVisible, true)
        for (code, text) in [(2, "d"), (11, "b"), (36, "\r")] as [(UInt16, String)] {
            sheet?.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: now, windowNumber: sheet!.windowNumber, context: nil,
                                              characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertEqual(trusted, ["db"])
        XCTAssertNotEqual(sheet?.isVisible, true)
        XCTAssertEqual(answers, [])
    }

    /// The panel gets the keyboard and keeps it, and the field of the PIN has the focus.
    func testThePINFieldTakesTheKeyboard() {
        let c = make(commit(), .pin(.first)), w = DeskCardWindow(c, screen: CGRect(x: 0, y: 0, width: 1280, height: 800))
        c.onAnswer = { self.answers.append($0) }
        w.open()
        defer { w.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        XCTAssertFalse(w.panel.isKeyWindow)
        let top = CGPoint(x: 200, y: w.panel.frame.height - 28)
        send(w.panel, .leftMouseDown, top)
        send(w.panel, .leftMouseUp, top)
        now += 1
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(w.panel.isKeyWindow)
        XCTAssertTrue(c.pinHasFocus)
        XCTAssertTrue(w.panel.firstResponder is NSText, "\(String(describing: w.panel.firstResponder))")
        for (code, text) in [(18, "1"), (19, "2"), (20, "3"), (21, "4"), (23, "5"), (22, "6"), (36, "\r")] as [(UInt16, String)] {
            w.panel.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: now, windowNumber: w.panel.windowNumber, context: nil,
                                               characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(answers, [.pin("123456")])
    }

    /// Command-Q for the app behind the card does not reach the menu of this one.
    func testCommandKeysStopAtTheCard() {
        let c = make(commit()), w = DeskCardWindow(c, screen: CGRect(x: 0, y: 0, width: 1280, height: 800))
        w.open()
        defer { w.close() }
        c.clickedCard()
        XCTAssertTrue(w.panel.isKeyWindow)
        now += 1
        func command(_ k: String) -> Bool {
            w.panel.performKeyEquivalent(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: now, windowNumber: w.panel.windowNumber,
                                                                context: nil, characters: k, charactersIgnoringModifiers: k, isARepeat: false, keyCode: 0)!)
        }
        XCTAssertTrue(command("q"))
        XCTAssertTrue(command("w"))
        XCTAssertEqual(answers, [])
        XCTAssertTrue(command("."))
        XCTAssertEqual(answers, [.denied])
        // The small panel after an approval gives the keyboard back.
        c.show(card(commit(), .waitingForOwner(.yubiKey))) { _ in }
        w.phaseChanged()
        XCTAssertFalse(w.panel.isKeyWindow)
        XCTAssertFalse(w.panel.canBecomeKey)
        XCTAssertTrue(w.panel.isVisible)
        XCTAssertFalse(c.state.hasKeyboard)
    }

    private func send(_ p: NSPanel, _ type: NSEvent.EventType, _ at: CGPoint) {
        p.sendEvent(NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: now, windowNumber: p.windowNumber, context: nil, eventNumber: 0,
                                       clickCount: 1, pressure: 1)!)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
}
#endif
