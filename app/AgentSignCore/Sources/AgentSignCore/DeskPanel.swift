#if os(macOS)
import AppKit
import SwiftUI

/// The card of the desk, the same as on the iPhone. After Approve it is a small panel that names the
/// request until its end.
struct DeskCardView: View {
    @ObservedObject var controller: DeskCardController
    /// The most height that the screen has for it.
    let space: CGFloat
    /// In the real panel: gets the size that the card wants. The panel then moves to it.
    var onSize: ((CGSize) -> Void)?
    @State private var height: CGFloat = 0
    @FocusState private var fieldHasFocus: Bool

    var body: some View {
        if let onSize {
            WantedHeight {
                card
                Color.clear.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            }
            .environment(\.cardFillsPanel, true)
            .onChange(of: CGSize(width: controller.isSmall ? Theme.Size.smallPanelWidth : Theme.Size.cardWidth, height: height)) { onSize($1) }
        } else {
            card.fixedSize()
        }
    }

    private var card: some View {
        ApprovalCardView(controller.model, isSmall: controller.isSmall, space: space, focused: controller.focus, actions: controller.actions) {
            if controller.hasPINField { field.padding(.top, Theme.Space.m) }
        }
    }

    /// Secure: the PIN is never shown, and it goes to ssh-add through a pipe.
    private var field: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        return SecureField("", text: $controller.pin, prompt: Text(verbatim: CardText.pinField).foregroundStyle(Theme.Ink.secondary))
            .textFieldStyle(.plain)
            .textRole(.row)
            .focused($fieldHasFocus)
            .disabled(!controller.pinWorks)
            .accessibilityLabel(Text(verbatim: CardText.pinField))
            .accessibilityIdentifier("card.pin")
            .padding(.horizontal, Theme.Space.s)
            .frame(minHeight: Theme.Size.timeButton)
            .background(Theme.cardSurface, in: shape)
            .overlay(shape.strokeBorder(controller.pinHasFocus ? Theme.Ink.link : Theme.controlBorder, lineWidth: controller.pinHasFocus ? 2 : 1))
            .opacity(controller.pinWorks ? 1 : Theme.Opacity.notReady)
            // A field that is off cannot take the focus, so it gets it again when it works.
            .onChange(of: controller.pinHasFocus && controller.pinWorks, initial: true) { _, on in fieldHasFocus = on }
    }
}

/// The floating panel of a card. It never activates the app, and it takes the keyboard only when the
/// owner gives it.
public final class DeskNSPanel: NSPanel {
    /// nil in a picture of a sample: then it is a plain panel.
    var controller: DeskCardController?
    var mayTakeKeyboard = true
    /// Where the click that goes on now began, and where the panel was.
    private var clickStart: (at: NSPoint, origin: NSPoint)?

    /// The panel around a card, not on the screen yet. The real card and the samples use this.
    public init(card host: NSView) {
        super.init(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hasShadow = true
        // The owner works in another app while the card is up.
        hidesOnDeactivate = false
        contentView = host
        setContentSize(host.fittingSize)
    }

    override public var canBecomeKey: Bool { mayTakeKeyboard }

    override public func sendEvent(_ e: NSEvent) {
        guard let controller else { return super.sendEvent(e) }
        switch e.type {
        case .leftMouseDown:
            controller.mouseDown(at: e.timestamp)
            clickStart = (e.locationInWindow, frame.origin)
            // The field of the PIN is a view of AppKit. A click in it gives the card the keyboard.
            if controller.hasPINField, let v = contentView?.hitTest(e.locationInWindow), v is NSTextField || v is NSText {
                guard controller.pinWorks else { return }
                if !isKeyWindow { controller.clickedCard() }
                clickStart = nil
            }
            super.sendEvent(e)
        case .leftMouseUp:
            super.sendEvent(e)
            // Not a tap gesture around the card: beside a secure field, SwiftUI does not call it.
            let end = e.locationInWindow
            let isClick = clickStart.map { hypot(end.x - $0.at.x, end.y - $0.at.y) < 4 && $0.origin == frame.origin } == true
            clickStart = nil
            DispatchQueue.main.async { MainActor.assumeIsolated { controller.mouseUp(isClick: isClick) } }
        case .keyDown:
            if !take(e, controller) { super.sendEvent(e) }
        default: super.sendEvent(e)
        }
    }

    /// Command-Q and Command-W must not reach the menu of the app: the owner means the app behind the card.
    override public func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard let controller, isKeyWindow else { return super.performKeyEquivalent(with: e) }
        guard e.modifierFlags.contains(.command) else { return false }
        switch e.charactersIgnoringModifiers {
        case ".": controller.key(.escape, isRepeat: e.isARepeat)
        case "v", "a", "x", "c": if controller.pinHasFocus { return super.performKeyEquivalent(with: e) }
        default: break
        }
        return true
    }

    /// The card handles Tab and the arrows itself, so they work without "Keyboard navigation" in the
    /// settings of the system. False: the key is for the field, or for VoiceOver.
    private func take(_ e: NSEvent, _ c: DeskCardController) -> Bool {
        let flags = e.modifierFlags.intersection([.command, .control, .option])
        guard flags.isEmpty else { return false }
        let key: DeskCardController.Key
        switch e.keyCode {
        case 48: key = .tab(back: e.modifierFlags.contains(.shift))
        case 36, 76: key = .enter
        case 53: key = .escape
        case 49: key = .space
        case 123: key = .left
        case 124: key = .right
        default: key = .other
        }
        if c.pinHasFocus {
            switch key {
            case .tab, .enter, .escape: break
            default: return false
            }
        }
        c.key(key, isRepeat: e.isARepeat)
        return true
    }
}

/// The window of one request, from its card to its end, and the sheet that trusts its host key.
@MainActor
final class DeskCardWindow: NSObject, NSWindowDelegate {
    let controller: DeskCardController
    let panel: DeskNSPanel
    private(set) var trustPanel: DeskNSPanel?
    private let screen: CGRect
    private var timer: Timer?
    private var isPlaced = false
    /// Where the panel moves to now.
    private var target: CGRect?
    private var mover: Timer?
    /// The keyboard goes back to the app that had it.
    private var isGivingBack = false
    var onClosed: () -> Void = {}

    /// `screen`: for a test. Else the screen with the pointer.
    init(_ controller: DeskCardController, screen: CGRect? = nil) {
        self.controller = controller
        self.screen = screen ?? (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1280, height: 720)
        var resized: (CGSize) -> Void = { _ in }
        let host = NSHostingView(rootView: DeskCardView(controller: controller, space: DeskPlace.space(self.screen), onSize: { resized($0) }))
        // Once the size that the card wants. From then on the panel sets the size.
        host.sizingOptions = .intrinsicContentSize
        let size = host.intrinsicContentSize
        host.sizingOptions = []
        panel = DeskNSPanel(card: host)
        super.init()
        panel.controller = controller
        panel.mayTakeKeyboard = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.delegate = self
        resized = { [weak self] in self?.place($0) }
        controller.onKeyboard = { [weak self] on in on ? self?.takeKeyboard() : self?.giveKeyboardBack() }
        controller.onClose = { [weak self] in self?.close() }
        controller.onTrust = { [weak self] in self?.openTrust() }
        place(size)
    }

    private var lessMotion: Bool { Theme.lessMotion ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Shows the card, and leaves the keyboard where it is. `follows`: in the place of the card before it.
    func open(follows: Bool = false) {
        titleChanged()
        panel.alphaValue = 0
        let frame = panel.frame
        if follows, !lessMotion { panel.setFrameOrigin(NSPoint(x: frame.minX + Theme.Space.m, y: frame.minY)) }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup {
            $0.duration = !follows ? 0.12 : lessMotion ? 0.2 : 0.25
            $0.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
        if panel.frame != frame { move(to: frame, in: 0.25) { 1 - pow(1 - $0, 3) } }
        let t = Timer(timeInterval: DeskCardController.beat, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        // Also while a menu is open.
        RunLoop.main.add(t, forMode: .common)
        timer = t
        trustPanel?.orderFrontRegardless()
    }

    private func tick() {
        controller.tick()
        phaseChanged()
    }

    /// After DeskSigner changed the card.
    func phaseChanged() {
        titleChanged()
        if controller.isSmall, panel.isKeyWindow { giveKeyboardBack() }
        if controller.state.phase.isOver { form.requestEnded = true }
    }

    private func titleChanged() { if panel.title != controller.title { panel.title = controller.title } }

    private func place(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let frame = DeskPlace.frame(size, now: isPlaced ? target ?? panel.frame : nil, screen: screen)
        isPlaced = true
        guard frame != target ?? panel.frame else { return }
        if panel.isVisible, !lessMotion {
            move(to: frame, in: 0.2) { $0 * $0 * (3 - 2 * $0) }
        } else {
            target = nil
            panel.setFrame(frame, display: true)
            panel.invalidateShadow()
        }
    }

    /// Step by step, so that the card is drawn new for each size. The animation of AppKit stretches its picture.
    private func move(to frame: CGRect, in seconds: TimeInterval, _ curve: @escaping (CGFloat) -> CGFloat) {
        let from = panel.frame, began = ProcessInfo.processInfo.systemUptime
        target = frame
        mover?.invalidate()
        let t = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return t.invalidate() }
                let part = min(1, (ProcessInfo.processInfo.systemUptime - began) / seconds)
                self.panel.setFrame(part == 1 ? frame : DeskPlace.between(from, frame, curve(part)), display: true)
                if part == 1 {
                    t.invalidate()
                    self.target = nil
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        mover = t
    }

    func windowDidResize(_ n: Notification) { panel.invalidateShadow() }

    /// `fades`: another card comes in its place.
    func close(fades: Bool = false) {
        guard timer != nil else { return }
        if fades { giveKeyboardBack() }
        timer?.invalidate()
        timer = nil
        mover?.invalidate()
        panel.controller = nil
        if fades {
            panel.ignoresMouseEvents = true
            NSAnimationContext.runAnimationGroup {
                $0.duration = lessMotion ? 0.2 : 0.12
                panel.animator().alphaValue = 0
            } completionHandler: { [panel] in MainActor.assumeIsolated { panel.orderOut(nil) } }
        } else {
            panel.orderOut(nil)
        }
        form.requestEnded = true
        // The sheet goes on without its card.
        if trustPanel != nil { Self.withSheet.append(self) }
        onClosed()
    }

    // MARK: Keyboard

    private func takeKeyboard() {
        panel.mayTakeKeyboard = true
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(nil)
        controller.keyboard(panel.isKeyWindow)
    }

    private func giveKeyboardBack() {
        guard panel.isKeyWindow else { return }
        panel.mayTakeKeyboard = false
        // A panel gives the keyboard back only when it leaves the screen, so it leaves for no time.
        panel.orderOut(nil)
        panel.orderFrontRegardless()
        controller.keyboard(panel.isKeyWindow)
    }

    func windowDidBecomeKey(_ n: Notification) { controller.keyboard(true) }

    func windowDidResignKey(_ n: Notification) {
        panel.mayTakeKeyboard = false
        controller.keyboard(false)
    }

    // MARK: Trust

    /// A window of its own over the card: it stays when the request ends, because the key can still be
    /// trusted. Its Return never reaches the card.
    private func openTrust() {
        guard trustPanel == nil, let work = controller.card.trust,
              let key = HostKeyToTrust(controller.card.review, pins: controller.card.pins) else { return }
        let p = DeskNSPanel(card: NSView())
        p.isReleasedWhenClosed = false
        p.animationBehavior = .none
        trustPanel = p
        controller.sheet(isOpen: true)
        fill(p, key, work)
        p.setFrame(DeskPlace.frame(p.frame.size, now: CGRect(x: panel.frame.midX, y: panel.frame.maxY - 2 * Theme.Space.xl, width: 0, height: 0), screen: screen), display: true)
        // The owner clicked the link to type a name.
        p.makeKeyAndOrderFront(nil)
    }

    /// The windows whose card is gone, and whose sheet is still open.
    private static var withSheet: [DeskCardWindow] = []
    private let form = TrustPanelState()

    private func fill(_ p: DeskNSPanel, _ key: HostKeyToTrust, _ work: @escaping (String) throws -> Review) {
        let host = NSHostingView(rootView: TrustPanelView(state: form, key: key, trust: { [weak self] in self?.trust($0, work) }, cancel: { [weak self] in self?.closeTrust() },
                                                          onSize: { [weak p, screen] size in
            guard let p, size.height > 0 else { return }
            p.setFrame(DeskPlace.frame(size, now: p.frame, screen: screen), display: true)
            p.invalidateShadow()
        }))
        host.sizingOptions = []
        p.contentView = host
        p.setContentSize(host.fittingSize)
        p.title = CardText.Trust.title
    }

    /// Also for a request that ended. `controller` then only ignores the new review.
    func trust(_ name: String, _ work: (String) throws -> Review) -> String? {
        do { controller.trusted(try work(name)) } catch { return "\(error)" }
        closeTrust()
        return nil
    }

    private func closeTrust() {
        trustPanel?.orderOut(nil)
        trustPanel = nil
        controller.sheet(isOpen: false)
        Self.withSheet.removeAll { $0 === self }
    }
}

/// Keeps what the owner typed when the request ends under the sheet.
@MainActor
private final class TrustPanelState: ObservableObject {
    @Published var requestEnded = false
}

private struct TrustPanelView: View {
    @ObservedObject var state: TrustPanelState
    let key: HostKeyToTrust
    let trust: (String) -> String?
    let cancel: () -> Void
    let onSize: (CGSize) -> Void

    var body: some View {
        DeskTrustView(key: key, requestEnded: state.requestEnded, trust: trust, cancel: cancel)
            .onExitCommand(perform: cancel)
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { onSize($0) }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// Shows the cards of DeskSigner on the screen, one request at a time. DeskSigner calls it from
/// background threads, and everything here runs on the main thread.
public final class PanelApprover: DeskApprover, @unchecked Sendable {
    /// What the app around the card does.
    public struct Hooks {
        /// The owner wants a sound for a new request.
        public var playsSound: @MainActor () -> Bool
        /// Opens the main window, for a key that needs work.
        public var openApp: @MainActor () -> Void
        /// "Did not expect this?"
        public var unexpected: @MainActor () -> Void

        public init(playsSound: @escaping @MainActor () -> Bool = { false }, openApp: @escaping @MainActor () -> Void = {},
                    unexpected: @escaping @MainActor () -> Void = {}) {
            self.playsSound = playsSound
            self.openApp = openApp
            self.unexpected = unexpected
        }
    }

    /// The answer to one question. The first one counts.
    private final class Question: @unchecked Sendable {
        private let lock = NSLock(), done = DispatchSemaphore(value: 0)
        private var value: DeskAnswer?

        func answer(_ a: DeskAnswer) {
            lock.lock(); defer { lock.unlock() }
            guard value == nil else { return }
            value = a
            done.signal()
        }

        var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return value == nil }

        func wait(until end: Date) -> DeskAnswer {
            // No answer in time is not a Deny. An answer in the last moment still counts.
            _ = done.wait(timeout: .now() + max(0, end.timeIntervalSinceNow))
            answer(.timedOut)
            lock.lock(); defer { lock.unlock() }
            return value ?? .timedOut
        }
    }

    private let hooks: Hooks
    private let lock = NSLock()
    private var time: Int?
    // The rest is for the main thread only.
    @MainActor private(set) var window: DeskCardWindow?
    @MainActor private var question: Question?
    @MainActor private var others = 0
    /// The last request with a sound. One sound for each request.
    @MainActor private var rang: String?
    @MainActor var play: () -> Void = { NSSound(named: "Glass")?.play() }

    private let screen: CGRect?
    private let defaults: UserDefaults

    public convenience init(hooks: Hooks = Hooks()) { self.init(hooks: hooks, screen: nil) }

    /// `screen` and `defaults`: for a test or a recording.
    init(hooks: Hooks, screen: CGRect?, defaults: UserDefaults = .standard) {
        (self.hooks, self.screen, self.defaults) = (hooks, screen, defaults)
    }

    public func pickedDuration() -> Int? { lock.lock(); defer { lock.unlock() }; return time }

    private func onMain(_ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }

    public func ask(_ card: DeskCard) -> DeskAnswer {
        let q = Question()
        onMain { self.ask(card, q) }
        let a = q.wait(until: card.deadline)
        onMain { if self.question === q { self.window?.controller.stopAsking() } }
        return a
    }

    public func dismiss() { onMain { self.question?.answer(.timedOut) } }

    public func othersWait(_ count: Int) {
        onMain {
            self.others = count
            self.window?.controller.othersWait = count
        }
    }

    public func show(_ card: DeskCard, press: @escaping (CardModel.Button.Action) -> Void) {
        onMain {
            guard let w = self.window, w.controller.requestID == card.request.id else { return }
            w.controller.show(card, press: press)
            w.phaseChanged()
        }
    }

    /// Gives the open card the keyboard. It answers nothing. False: no card waits for an answer.
    @MainActor
    @discardableResult
    public func showRequest() -> Bool {
        guard let c = window?.controller, c.isAsking else { return false }
        c.showRequest()
        return true
    }

    /// Takes the panel away. An open question ends with no answer.
    @MainActor
    public func close() {
        question?.answer(.timedOut)
        window?.close()
    }

    @MainActor
    private func ask(_ card: DeskCard, _ q: Question) {
        question = q
        guard q.isOpen else { return }
        if let w = window, w.controller.requestID != card.request.id {
            // The end of the last request stays long enough to be read.
            let wait = w.controller.freeIn
            if wait > 0 {
                w.controller.waitsForNext = true
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                    MainActor.assumeIsolated {
                        w.controller.waitsForNext = false
                        if self.question === q { self.ask(card, q) }
                    }
                }
                return
            }
            return ask(make(card, after: w), card, q)
        }
        ask(window ?? make(card), card, q)
    }

    @MainActor
    private func ask(_ w: DeskCardWindow, _ card: DeskCard, _ q: Question) {
        w.controller.onAnswer = { [weak self, weak c = w.controller] a in
            guard let self else { return }
            lock.lock()
            time = c?.picked
            lock.unlock()
            q.answer(a)
        }
        w.controller.ask(card)
        w.phaseChanged()
    }

    @MainActor
    private func make(_ card: DeskCard, after last: DeskCardWindow? = nil) -> DeskCardWindow {
        let c = DeskCardController(card, defaults: defaults), w = DeskCardWindow(c, screen: screen)
        c.othersWait = others
        c.onOpenApp = hooks.openApp
        c.onUnexpected = hooks.unexpected
        w.onClosed = { [weak self, weak w] in if let w, self?.window === w { self?.window = nil } }
        window = w
        // Both at once, so the place is never empty.
        last?.close(fades: true)
        w.open(follows: last != nil)
        // The same request can open a card again.
        if rang != card.request.id {
            rang = card.request.id
            if hooks.playsSound() { play() }
        }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: "New request: \(c.model.oneLine)", .priority: NSAccessibilityPriorityLevel.high.rawValue])
        return w
    }
}
#endif
