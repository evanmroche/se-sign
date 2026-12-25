import Foundation

/// Runs one card of the demo. The real checks read an invented request, and the owner can look, choose and
/// answer. Every way ends with nothing signed and nothing sent: there is no other end, no relay, no key and
/// no history here.
@MainActor
public final class DemoController: ObservableObject {
    public enum End: Sendable, CaseIterable {
        /// After Try Approve.
        case ended
        case denied
        case expired

        var words: Words {
            switch self {
            case .ended: return Words(.gray, "Demo ended. Nothing was signed.", "With a real request, the signature now goes to your relay.")
            case .denied: return Words(.gray, "Denied in the demo. Nothing was sent.")
            case .expired: return Words(.gray, "The time is over", "A real request ends in the same way.")
            }
        }

        var symbol: Symbols { self == .expired ? .expired : .denied }
    }

    public enum Phase: Equatable, Sendable {
        case open
        /// Face ID shows.
        case asking
        case over(End)
    }

    /// It has no button Approve, in any phase.
    @Published public private(set) var card: CardModel
    public private(set) var phase: Phase { didSet { draw() } }
    public let example: DemoExample
    /// Nil: this card has no Try Approve, because the checks refuse the request or the card is over.
    public var tryIsReady: Bool? { phase == .open ? tryReady : nil }

    private let review: Review
    private let ends: Date
    private let words: DeviceWords
    private var state: CardState { didSet { if state != oldValue { draw() } } }
    private var tryReady: Bool?
    private let now: () -> Date
    private let newPrompt: () -> DemoAsking
    /// The try that is open.
    private var prompt: DemoAsking?
    private var ticker: Task<Void, Never>?

    public convenience init(_ example: DemoExample, showDetails: Bool = false) {
        self.init(example, showDetails: showDetails, words: .current, now: { Date() }, newPrompt: { DemoPrompt() })
    }

    /// `left`: the seconds that the request still has.
    init(_ example: DemoExample, showDetails: Bool = false, phase: Phase = .open, left: Int = DemoRequest.seconds, words: DeviceWords,
         now: @escaping () -> Date, newPrompt: @escaping () -> DemoAsking) {
        let start = now()
        self.example = example
        self.phase = phase
        self.words = words
        self.now = now
        self.newPrompt = newPrompt
        review = DemoRequest(example, now: start).review
        ends = start.addingTimeInterval(TimeInterval(left))
        var s = CardState(phase: .ready, timeLeft: left, now: start)
        s.choices = CardChoices(showDetails: showDetails)
        state = s
        (card, tryReady) = Self.draw(review, s, phase, words)
    }

    deinit {
        ticker?.cancel()
        prompt?.stop()
    }

    // MARK: The card

    private func draw() { (card, tryReady) = Self.draw(review, state, phase, words) }

    /// The real card, without everything that a real request can do.
    private static func draw(_ review: Review, _ state: CardState, _ phase: Phase, _ words: DeviceWords) -> (CardModel, Bool?) {
        var s = state
        switch phase {
        case .open: s.phase = .ready
        case .asking: s.phase = .waitingForOwner(.biometry)
        case .over: s.phase = .ended(.sample)
        }
        var card = CardModel(review, relay: DemoRequest.relay, state: s, words: words)
        // The rules of the real button: the switches, the time, and the warnings that must be read.
        let ready = card.approve?.isReady
        card.becomeDemo()
        switch phase {
        case .open: break
        case .asking: card.footer.result?.words.sentence = DemoPrompt.reason
        case .over(let end): card.footer.result = .init(symbol: end.symbol.rawValue, words: end.words)
        }
        return (card, ready)
    }

    // MARK: On the screen

    public func appeared() {
        guard ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled, self?.tick() == true {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
        }
    }

    /// The card went away, or a real request came.
    public func stop() {
        ticker?.cancel()
        ticker = nil
        dropPrompt()
        if phase == .asking { phase = .open }
    }

    /// False: the card is over.
    @discardableResult
    func tick() -> Bool {
        if case .over = phase { return false }
        let t = now(), left = max(0, Int(ends.timeIntervalSince(t).rounded(.up)))
        if left != state.timeLeft {
            var s = state
            (s.timeLeft, s.now) = (left, t)
            state = s
        }
        if left == 0 { end(.expired) }
        return left > 0
    }

    // MARK: What the owner does

    public func pick(_ seconds: Int) {
        if phase == .open, review.durations.contains(seconds) { state.choices.pick(seconds) }
    }

    public func set(_ danger: Danger, _ on: Bool) {
        if phase == .open { state.choices.set(danger, on) }
    }

    public func openSubject() { state.choices.subjectOpened = true }
    public func open(_ f: CardFold) { state.choices.opened.insert(f) }
    public func showDetails(_ on: Bool) { state.choices.showDetails = on }
    public func warningsSeen(_ seen: Bool) { state.choices.warningsSeen = seen }

    public func deny() {
        if phase == .open { end(.denied) }
    }

    /// Asks as a real card does, and then ends. The answer of Face ID changes only what the card says.
    public func tryApprove() {
        guard tick(), tryIsReady == true else { return }
        let p = newPrompt()
        guard p.isUsable else {
            p.stop()
            return end(.ended)
        }
        prompt = p
        phase = .asking
        Task { [weak self] in
            let goesOn = await p.ask()
            p.stop()
            guard let self, self.phase == .asking else { return }
            self.prompt = nil
            if goesOn { self.end(.ended) } else { self.phase = .open }
        }
    }

    private func end(_ e: End) {
        dropPrompt()
        phase = .over(e)
    }

    private func dropPrompt() {
        prompt?.stop()
        prompt = nil
    }
}

/// The card that is open in the demo, and the way to the next one.
@MainActor
public final class DemoRun: ObservableObject {
    @Published public private(set) var card: DemoController
    private let showsDetails: Bool

    public init(_ first: DemoExample = .login, showDetails: Bool = false) {
        card = DemoController(first, showDetails: showDetails)
        showsDetails = showDetails
    }

    init(_ card: DemoController) { (self.card, showsDetails) = (card, false) }

    public func next() {
        card.stop()
        card = DemoController(card.example.next, showDetails: showsDetails)
    }

    public func stop() { card.stop() }
}
