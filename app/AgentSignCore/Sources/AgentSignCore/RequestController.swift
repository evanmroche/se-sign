import Foundation
import LocalAuthentication

/// The calls of a card to its relay.
@MainActor
public protocol RequestRelay {
    func fetch(_ id: String) async throws -> SignRequest
    func answer(_ id: String, approve: Bool, signature: Data?) async throws -> SignRequest
    /// This device's clock minus the relay's, when it is known.
    var clockAhead: TimeInterval? { get }
}

/// One try to sign. Each approval gets a new one, with its own prompt.
@MainActor
public protocol SigningAttempt: AnyObject {
    var waiting: RequestPhase.Waiting { get }
    /// What Approve sends: a signature, or a certificate for `duration` seconds.
    func sign(_ r: SignRequest, review: Review, relay: Relay, duration: Int?) async throws -> Data
    /// Takes the prompt away. A signature that still comes is never sent.
    nonisolated func invalidate()
}

/// What a card reads and keeps on this device.
@MainActor
public protocol RequestStore {
    func checkContext() -> CheckContext
    /// The number of this request among those of its relay in the last 5 minutes.
    func requestNumber(rk: String, id: String, now: Date) -> Int
    func deniedMinutesAgo(_ review: Review, now: Date) -> Int?
    func denied(_ review: Review, at now: Date)
    /// The relay confirmed the approval. `accessUntil`: the end of new logins, for SSH access.
    func approved(_ r: SignRequest, _ review: Review, relay: Relay, accessUntil: Date?)
    func log(_ entry: HistoryEntry)
}

public enum RequestHaptic: Equatable, Sendable { case success, warning, error, light, selection }

/// Everything outside of the controller, so that a test needs no network, keychain or real time.
@MainActor
public struct RequestServices {
    public var relay: RequestRelay
    public var newAttempt: () -> SigningAttempt
    public var store: RequestStore
    public var haptic: (RequestHaptic) -> Void
    public var now: () -> Date
    public var sleep: (TimeInterval) async throws -> Void

    public init(relay: RequestRelay, newAttempt: @escaping () -> SigningAttempt, store: RequestStore,
                haptic: @escaping (RequestHaptic) -> Void = { _ in }, now: @escaping () -> Date = { Date() },
                sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.relay = relay
        self.newAttempt = newAttempt
        self.store = store
        self.haptic = haptic
        self.now = now
        self.sleep = sleep
    }
}

/// Runs the card of one request: loads it, counts the time, asks the owner, and says how it ended.
/// The view draws `card` and passes on what the owner does.
///
/// Only a signed answer of the relay ends a request. This device's clock only takes the buttons
/// away, and then the controller asks the relay.
@MainActor
public final class RequestController: ObservableObject {
    /// The buttons work this long after they are on the screen with their final content.
    static let wait: TimeInterval = 1
    static let refreshEvery: TimeInterval = 3
    /// When the time is over: each second at first, then as always, then no more.
    static let askQuickly: TimeInterval = 5
    static let askAtMost: TimeInterval = 35
    /// How often the controller looks at the clock.
    static let beat: TimeInterval = 0.2

    @Published public private(set) var card: CardModel
    public private(set) var review: Review?
    public private(set) var request: SignRequest?
    public var phase: RequestPhase { state.phase }
    public var choices: CardChoices { state.choices }

    public let relay: Relay
    public let requestID: String
    /// The card is done, so the host can close it. The host must close only this card.
    public var onFinished: (() -> Void)?
    /// A button that only the host can serve, such as `openApp`.
    public var onAction: ((CardModel.Button.Action) -> Void)?

    // What only the host knows. See `CardState`.
    public var waiting: Int { get { state.waiting } set { state.waiting = newValue } }
    public var canClose: Bool { get { state.canClose } set { state.canClose = newValue } }
    public var voiceOver: Bool { get { state.voiceOver } set { state.voiceOver = newValue } }
    /// A sheet is open over the card, so the card must not close by itself under it.
    public var isCovered = false {
        // The owner needs time to look at the card again.
        didSet { if oldValue, !isCovered { cameBack() } }
    }

    private let services: RequestServices
    private let words: DeviceWords
    private var state: CardState { didSet { if state != oldValue { draw() } } }

    private var ticker: Task<Void, Never>?
    private var isOnScreen = false
    /// The wait before the buttons work counts from here.
    private var waitFrom = Date.distantPast
    private var firstSeen = Date.distantPast
    /// True after the owner could answer on this card. Only then its end is news.
    private var wasOpen = false
    private var endedAt: Date?
    private var isFinished = false

    private var isAsking = false
    private var lastAsked = Date.distantPast
    private var timeUpSince = Date.distantPast
    private var clockAhead: TimeInterval?
    /// The relay said "still open" after the end that its clock gives, so its clock cannot be read.
    private var countsFromFirstSeen = false

    /// The try that may still sign. A signature of any other one is thrown away.
    private var attempt: SigningAttempt?
    /// The last answer that left this device, and that the relay did not refuse.
    private var sent: RequestPhase.Answer?
    private var unconfirmedSince = Date.distantPast

    /// `cached`: a checked answer of the relay, to show at once.
    public init(relay: Relay, requestID: String, cached: SignRequest? = nil, services: RequestServices,
                words: DeviceWords, showDetails: Bool = false) {
        self.relay = relay
        self.requestID = requestID
        self.services = services
        self.words = words
        var s = CardState(phase: .loading, timeLeft: 0, now: services.now())
        s.choices = CardChoices(showDetails: showDetails)
        state = s
        card = CardModel(nil, relay: relay.name, state: s, words: words)
        clockAhead = services.relay.clockAhead
        if let cached, cached.id == requestID { received(cached, askedAt: services.now()) }
    }

    deinit {
        ticker?.cancel()
        attempt?.invalidate()
    }

    private func draw() {
        let new = CardModel(review, relay: relay.name, state: state, words: words)
        if new != card { card = new }
    }

    // MARK: On the screen

    /// Loads the request. Works before the card is on the screen.
    public func start() {
        guard ticker == nil, !isFinished else { return }
        let sleep = services.sleep
        ticker = Task { [weak self] in
            while !Task.isCancelled, self?.tick() != nil {
                do { try await sleep(Self.beat) } catch { return }
            }
        }
    }

    /// The buttons are on the screen now.
    public func appeared() {
        isOnScreen = true
        restartWait()
        start()
    }

    /// The app or the card came back to the front.
    public func cameBack() { restartWait() }

    /// The card went away. This answers nothing.
    public func disappeared() {
        isOnScreen = false
        ticker?.cancel()
        ticker = nil
        cancel()
        if case .notConfirmed(timeOver: false) = phase { log(.notConfirmed) }
    }

    private func restartWait() {
        waitFrom = services.now()
        if phase == .ready { state.phase = .notReady }
    }

    // MARK: What the owner does

    public func perform(_ action: CardModel.Button.Action) {
        switch action {
        case .approve: approve()
        case .deny, .denyAgain: deny()
        case .cancel: cancel()
        case .close: finish()
        case .checkAgain:
            lastAsked = .distantPast
            tick()
        case .tryAgain:
            if case .signFailed = phase { return sign() }
            guard case .loadFailed = phase else { return }
            state.phase = .loading
            lastAsked = .distantPast
            tick()
        case .unlock, .openApp, .openSettings, .copyPath: onAction?(action)
        }
    }

    /// Another time needs a new look at the card.
    public func pick(_ seconds: Int) {
        guard phase.isOpen, let review, review.durations.contains(seconds),
              review.time(picked: state.choices.time) != seconds else { return }
        state.choices.pick(seconds)
        restartWait()
        services.haptic(.selection)
    }

    public func set(_ danger: Danger, _ on: Bool) {
        if phase.isOpen { state.choices.set(danger, on) }
    }

    public func openSubject() { state.choices.subjectOpened = true }
    /// "Show all" of another long text.
    public func open(_ f: CardFold) { state.choices.opened.insert(f) }
    public func showDetails(_ on: Bool) { state.choices.showDetails = on }
    /// False while the end of the last notice was not on the screen.
    public func warningsSeen(_ seen: Bool) { state.choices.warningsSeen = seen }

    /// Trusts the unknown host key under the name that the owner typed, then runs the checks again.
    public func trustHost(as name: String) throws {
        guard let fp = review?.unknownHostKey else { return }
        try Store.trust(fp, as: name, relay: relay.name)
        recheck()
    }

    /// Runs the checks again, after the owner trusted the host key.
    public func recheck() {
        guard endedAt == nil, let request, let old = review, old.refusal == nil else { return }
        let new = check(request)
        guard new != old else { return }
        if old.unknownHostKey != nil, new.unknownHostKey == nil { state.trustedNow = true }
        // A prompt that is open belongs to the old text.
        cancel()
        review = new
        if phase.isOpen { open() }
        draw()
    }

    public func approve() {
        if phase == .ready { sign() }
    }

    private func sign() {
        showTime()
        guard endedAt == nil, let request, let review, state.timeLeft > 0 else { return }
        // The card has every rule: the switches, the whole subject, and the notices.
        var s = state
        s.phase = .ready
        guard CardModel(review, relay: relay.name, state: s, words: words).approve?.isReady == true else { return }
        let attempt = services.newAttempt(), time = review.time(picked: s.choices.time), relay = relay
        self.attempt = attempt
        state.phase = .waitingForOwner(attempt.waiting)
        Task { [weak self] in
            do {
                let signature = try await attempt.sign(request, review: review, relay: relay, duration: time)
                await self?.send(signature, of: attempt)
            } catch {
                self?.didNotSign(error, attempt)
            }
        }
    }

    private func didNotSign(_ error: Error, _ from: SigningAttempt) {
        guard attempt === from else { return }
        attempt = nil
        let e = error as? KeyError
        // A cancel is a decision to look again.
        if e?.canceled == true { return open() }
        failed(e?.trouble ?? .other("\(error)"))
    }

    private func failed(_ why: SignTrouble) {
        state.phase = .signFailed(why)
        services.haptic(.error)
    }

    /// Stops the prompt that is open, and goes back to the question.
    public func cancel() {
        guard case .waitingForOwner = phase else { return }
        dropAttempt()
        open()
    }

    private func dropAttempt() {
        attempt?.invalidate()
        attempt = nil
    }

    private func send(_ signature: Data, of from: SigningAttempt) async {
        guard attempt === from else { return }
        showTime()
        guard state.timeLeft > 0 else { return timeIsUp() }
        attempt = nil
        sent = .approve
        if review?.kind == .access { state.accessUntil = SSHCertificate.end(of: signature) }
        state.signedID = request.flatMap { GitObjectID.of($0, signature: signature) }
        state.phase = .sending(.approve)
        do {
            settle(try await services.relay.answer(requestID, approve: true, signature: signature))
        } catch {
            approveFailed(error)
        }
    }

    private func approveFailed(_ error: Error) {
        // The status is not signed, and neither is a text that only repeats it.
        guard let e = error as? RelayError, !e.unreachable, !e.unsigned, let status = e.status else { return unconfirmed() }
        if status == 409, let now = e.current { return settle(now) }
        // The relay may have taken the first of two sends.
        if status == 409 || status >= 500 || e.failedOver || e.resent || e.description.hasPrefix("HTTP ") { return unconfirmed() }
        sent = nil
        if let why = SignTrouble(e) { return failed(why) }
        switch RelayTrouble(e, relay: relay.name) {
        case .requestGone: end(.ended(.gone))
        case .other(let text): failed(.other(text))
        case let why: failed(.other(CardText.trouble(why, relay: relay.name, words).fact))
        }
    }

    /// The signature left this device, and nobody knows what became of it.
    private func unconfirmed() {
        state.phase = .notConfirmed(timeOver: false)
        unconfirmedSince = services.now()
        lastAsked = .distantPast
        if isOnScreen { services.haptic(.error) } else { log(.notConfirmed) }
    }

    public func deny() {
        switch phase {
        case .notReady, .ready, .refused, .changed, .signFailed, .denyNotSent, .pin, .noYubiKey: break
        default: return
        }
        guard request != nil else { return }
        sent = .deny
        state.phase = .sending(.deny)
        Task {
            do {
                settle(try await services.relay.answer(requestID, approve: false, signature: nil))
            } catch {
                denyFailed(error)
            }
        }
    }

    private func denyFailed(_ error: Error) {
        if let e = error as? RelayError, !e.unreachable, !e.unsigned {
            if e.status == 409, let now = e.current { return settle(now) }
            // It has ended, and the answer does not say how. So ask.
            if e.status == 409 { return timeIsUp() }
            if RelayTrouble(e, relay: relay.name) == .requestGone { return end(.ended(.gone)) }
        }
        state.phase = .denyNotSent
        services.haptic(.warning)
    }

    /// The relay's reply to an answer of this device.
    private func settle(_ r: SignRequest) {
        guard request?.sameContent(as: r) == true else { return sent == .approve ? unconfirmed() : changed() }
        request = r
        if let p = RequestPhase(endOf: r, sent: sent) { return end(p) }
        if sent == .approve { return unconfirmed() }
        state.phase = .denyNotSent
        services.haptic(.warning)
    }

    // MARK: Time

    private func showTime() {
        guard let request, endedAt == nil else { return }
        let now = services.now()
        let left = countsFromFirstSeen ? TimeLeft.sinceFirstSeen(request, first: firstSeen, now: now, limit: .infinity)
            : TimeLeft.untilExpiry(request, now: now, clockAhead: clockAhead ?? 0)
        guard left != state.timeLeft else { return }
        var s = state
        s.timeLeft = left
        s.now = now
        state = s
    }

    private func tick() {
        let now = services.now()
        if let endedAt {
            if !isCovered, let s = card.footer.closesAfter, now.timeIntervalSince(endedAt) >= s { finish() }
            return
        }
        showTime()
        if request != nil, state.timeLeft == 0 {
            switch phase {
            case .notReady, .ready, .waitingForOwner, .refused, .changed, .signFailed, .denyNotSent, .pin, .noYubiKey: timeIsUp()
            // One more question to the relay fits in, when the reply was lost at the end.
            case .notConfirmed where now.timeIntervalSince(unconfirmedSince) >= Self.askQuickly: return end(.notConfirmed(timeOver: true))
            default: break
            }
        }
        if case .timeUp = phase, now.timeIntervalSince(timeUpSince) >= Self.askAtMost { return end(.timeUp(gaveUp: true)) }
        if phase == .notReady, isOnScreen, now.timeIntervalSince(waitFrom) >= Self.wait { state.phase = .ready }
        if let every = askEvery(now), now.timeIntervalSince(lastAsked) >= every { ask() }
    }

    private func timeIsUp() {
        dropAttempt()
        timeUpSince = services.now()
        lastAsked = .distantPast
        state.phase = .timeUp(gaveUp: false)
    }

    // MARK: Asking the relay

    /// Nil: not now. Never while the owner is asked or an answer is on its way.
    private func askEvery(_ now: Date) -> TimeInterval? {
        switch phase {
        case .loading, .loadFailed, .notReady, .ready, .signFailed, .denyNotSent, .notConfirmed: return Self.refreshEvery
        // Another request than the one that was opened.
        case .refused: return request == nil ? nil : Self.refreshEvery
        case .timeUp: return now.timeIntervalSince(timeUpSince) < Self.askQuickly ? 1 : Self.refreshEvery
        default: return nil
        }
    }

    /// One call at a time.
    private func ask() {
        guard !isAsking else { return }
        isAsking = true
        let asked = services.now(), relay = services.relay, id = requestID
        Task { [weak self] in
            let answer: Result<SignRequest, Error>
            do { answer = .success(try await relay.fetch(id)) } catch { answer = .failure(error) }
            self?.took(answer, askedAt: asked)
        }
    }

    private func took(_ answer: Result<SignRequest, Error>, askedAt: Date) {
        isAsking = false
        lastAsked = services.now()
        // The reply to an answer that is on its way says more.
        if case .sending = phase { return }
        guard endedAt == nil else { return }
        switch answer {
        case .success(let r): received(r, askedAt: askedAt)
        case .failure(let error):
            let why = (error as? RelayError).map { RelayTrouble($0, relay: relay.name) } ?? .other("\(error)")
            if why == .requestGone {
                if sent != .approve { end(.ended(.gone)) }
            } else if request == nil {
                state.phase = .loadFailed(why)
            }
        }
    }

    private func received(_ r: SignRequest, askedAt: Date) {
        // The lowest value has the least delay in it.
        if let new = services.relay.clockAhead { clockAhead = min(clockAhead ?? new, new) }
        guard let shown = request else { return firstAnswer(r) }
        guard shown.sameContent(as: r) else {
            switch phase {
            // The text on the screen is what was signed, or nothing can be signed any more.
            case .notConfirmed, .timeUp, .changed: return
            default: return changed()
            }
        }
        request = r
        if let p = RequestPhase(endOf: r, sent: sent) { return end(p) }
        // Still open, although the time is over here: the clocks differ.
        guard case .timeUp = phase, askedAt >= timeUpSince else { return }
        clockAhead = services.relay.clockAhead
        showTime()
        if state.timeLeft == 0 {
            countsFromFirstSeen = true
            showTime()
        }
        if state.timeLeft > 0 { open() }
    }

    private func firstAnswer(_ r: SignRequest) {
        guard r.id == requestID else {
            // Nothing of it may show.
            var v = Review(method: "", status: .refused(""), kindLabel: "REQUEST", icon: "questionmark.circle", verb: "Request",
                           title: "Request", rows: [], body: [], unknownHostKey: nil, relayName: relay.name)
            v.refuse(.anotherRequest)
            review = v
            state.phase = .refused
            return
        }
        let now = services.now(), v = check(r)
        firstSeen = now
        request = r
        review = v
        if let p = RequestPhase(endOf: r) { return end(p) }
        state.requestNumber = services.store.requestNumber(rk: relay.rk, id: r.id, now: now)
        state.deniedMinutesAgo = services.store.deniedMinutesAgo(v, now: now)
        showTime()
        open()
    }

    /// The checks look at the content only. The state and the time are the work of the phase.
    private func check(_ r: SignRequest) -> Review {
        Checks.content(r, relay: relay, context: services.store.checkContext())
    }

    /// Asks the owner, from the start.
    private func open() {
        wasOpen = true
        restartWait()
        // After a Deny, nothing offers Approve again.
        if sent == .deny { state.phase = .denyNotSent }
        else if let why = review?.refusal { state.phase = why == .changed ? .changed : .refused }
        else { state.phase = .notReady }
    }

    private func changed() {
        dropAttempt()
        review?.refuse(.changed)
        state.phase = .changed
        log(.refused)
        draw()
    }

    // MARK: The end

    private func end(_ p: RequestPhase) {
        dropAttempt()
        endedAt = services.now()
        state.phase = p
        guard wasOpen else { return }
        if let r = HistoryEntry.result(p) { log(r) }
        switch p {
        case .approved:
            services.haptic(.success)
            if let review, let request {
                services.store.approved(request, review, relay: relay, accessUntil: review.kind == .access ? state.accessUntil : nil)
            }
        case .tooLate: services.haptic(.warning)
        case .denied:
            services.haptic(.light)
            if let review { services.store.denied(review, at: services.now()) }
        default: break
        }
    }

    private func log(_ result: HistoryEntry.Result) {
        guard let review, let request else { return }
        services.store.log(HistoryEntry(
            date: services.now(), review, request: request, relay: relay, result: result, asked: firstSeen,
            granted: sent == .approve ? review.time(picked: state.choices.time) : nil,
            reason: result == .ended ? card.footer.result?.words.fact : nil, words: words, state: state))
    }

    private func finish() {
        guard !isFinished else { return }
        disappeared()
        isFinished = true
        onFinished?()
    }
}

extension Checks {
    /// A review of the content only. The state and the time of a request are the work of the phase.
    static func content(_ r: SignRequest, relay: Relay, context: CheckContext) -> Review {
        var r = r, context = context
        r.state = "pending"
        r.result = nil
        context.now = .distantPast
        return review(r, relay: relay, context: context)
    }
}

extension SSHCertificate {
    /// The end time in a certificate that this device made. Nil when it cannot be read.
    static func end(of certificate: Data) -> Date? {
        var r = SSHReader(certificate)
        guard let type = try? r.text(), (try? r.string()) != nil else { return nil }
        // The nonce, then the key: a P-256 key also names its curve.
        for _ in 0..<(type.hasPrefix("ecdsa-") ? 2 : 1) { guard (try? r.string()) != nil else { return nil } }
        guard (try? r.uint64()) != nil, (try? r.uint32()) != nil, (try? r.string()) != nil, (try? r.string()) != nil,
              (try? r.uint64()) != nil, let end = try? r.uint64() else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(end))
    }
}

// MARK: The real services

extension RequestServices {
    /// A relay, this device's keychain, and the shared store.
    public static func live(_ relay: Relay) -> RequestServices {
        RequestServices(relay: RelayCalls(client: RelayClient(relay: relay)), newAttempt: { KeychainAttempt() },
                        store: SharedStore(), haptic: { $0.play() })
    }
}

struct RelayCalls: RequestRelay {
    let client: RelayClient

    func fetch(_ id: String) async throws -> SignRequest { try await Self.load(client, id) }

    /// Off the main thread: a request can hold 1 MiB.
    private nonisolated static func load(_ client: RelayClient, _ id: String) async throws -> SignRequest {
        try await client.fetch(id, within: 5).request()
    }

    func answer(_ id: String, approve: Bool, signature: Data?) async throws -> SignRequest {
        try await client.answer(id, approve: approve, signature: signature)
    }

    var clockAhead: TimeInterval? { RelayClient.clockAhead(client.relay.rk) }
}

/// Signs with a key of the Secure Enclave. Face ID shows when the key is used.
final class KeychainAttempt: SigningAttempt {
    let waiting = RequestPhase.Waiting.biometry
    private nonisolated let context = LAContext()

    func sign(_ r: SignRequest, review: Review, relay: Relay, duration: Int?) async throws -> Data {
        let context = context, reason = CardText.promptReason(review, picked: duration)
        return try await Task.detached(priority: .userInitiated) {
            guard let key = PhoneKey(name: r.key), let data = Data(base64Encoded: r.data) else { throw KeyError("Agent Sign cannot read the request.") }
            let sign = { (data: Data) in
                let signature = try Keys.sshSign(key, data, reason: reason, context: context)
                Store.noteKeyWorks(key.raw)
                return signature
            }
            guard let ca = Checks.check(for: r.key) as? SSHCertCheck else { return try sign(data) }
            guard let blob = Keys.publicKeyBlob(key) else {
                var e = KeyError("The SSH access key \(key.raw) is missing.")
                e.trouble = .keyMissing(key.raw)
                throw e
            }
            return try ca.certificate(request: r, data: data, relayName: relay.name, duration: duration, caKey: blob, sign: sign)
        }.value
    }

    nonisolated func invalidate() { context.invalidate() }
}

struct SharedStore: RequestStore {
    private static var count = RequestCount()
    private static let denialsKey = "recentDenials"
    private var defaults: UserDefaults { UserDefaults(suiteName: Store.appGroup) ?? .standard }

    func checkContext() -> CheckContext { Store.checkContext() }

    func requestNumber(rk: String, id: String, now: Date) -> Int { Self.count.number(rk: rk, id: id, now: now) }

    /// The app and the notification card share it.
    private var denials: RecentDenials {
        defaults.data(forKey: Self.denialsKey).flatMap { try? JSONDecoder().decode(RecentDenials.self, from: $0) } ?? RecentDenials()
    }

    func deniedMinutesAgo(_ review: Review, now: Date) -> Int? { denials.minutesAgo(review, now: now) }

    func denied(_ review: Review, at now: Date) {
        var d = denials
        d.add(review, at: now)
        defaults.set(try? JSONEncoder().encode(d), forKey: Self.denialsKey)
    }

    func approved(_ r: SignRequest, _ review: Review, relay: Relay, accessUntil: Date?) {
        Store.noteApproved(review)
        if let accessUntil { try? Store.addAccess(OpenAccess(id: r.id, relay: relay.name, rk: relay.rk, key: r.key, until: accessUntil)) }
    }

    func log(_ entry: HistoryEntry) { Store.add(entry) }
}

extension DeviceWords {
    /// The words for the device that runs this. An iPhone SE has Touch ID.
    public static var current: DeviceWords {
        #if os(macOS)
        return .mac
        #else
        let c = LAContext()
        // `biometryType` has no value before this call.
        _ = c.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        return DeviceWords(.iPhone, c.biometryType == .touchID ? .touchID : .faceID)
        #endif
    }
}

#if canImport(UIKit)
import UIKit

extension RequestHaptic {
    @MainActor func play() {
        switch self {
        case .success: UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .warning: UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case .error: UINotificationFeedbackGenerator().notificationOccurred(.error)
        case .light: UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .selection: UISelectionFeedbackGenerator().selectionChanged()
        }
    }
}
#else
extension RequestHaptic {
    /// A Mac gives none.
    func play() {}
}
#endif
