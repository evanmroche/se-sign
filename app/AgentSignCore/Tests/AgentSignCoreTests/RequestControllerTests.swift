import CryptoKit
import Foundation
import LocalAuthentication
import XCTest
@testable import AgentSignCore

/// The card from its first call to its end. The relay, Face ID, the clock and the store are fakes,
/// and all of them run on the main actor, so each test gives the same result each time.
@MainActor
final class RequestControllerTests: XCTestCase {
    typealias Reply = Result<SignRequest, Error>

    @MainActor final class World: RequestRelay, RequestStore {
        let core = CoreTests(), checks = CheckHardeningTests()
        // Whole tenths of a second, so no time is off by a rounding error.
        var tenths = 0
        var stopped = false
        var pins: [String: String] = [:]

        // The relay.
        var clockAhead: TimeInterval?
        /// What the relay says now. Nil: the call does not end before `reply` has a value.
        var reply: Reply?
        var answerReply: Reply?
        var fetches: [TimeInterval] = []
        var answers: [(approve: Bool, signature: Data?)] = []
        var running = 0, mostRunning = 0

        // The store.
        var entries: [HistoryEntry] = []
        var denials: [Review] = []
        var haptics: [RequestHaptic] = []
        var attempts: [Attempt] = []

        var seconds: TimeInterval { Double(tenths) / 10 }
        var now: Date { Date(timeIntervalSince1970: 1_000 + seconds) }

        private func wait(_ r: () -> Reply?) async throws -> SignRequest {
            while !stopped {
                if let r = r() { return try r.get() }
                await Task.yield()
            }
            throw CancellationError()
        }

        func fetch(_ id: String) async throws -> SignRequest {
            fetches.append(seconds)
            running += 1
            mostRunning = max(mostRunning, running)
            defer { running -= 1 }
            return try await wait { self.reply }
        }

        func answer(_ id: String, approve: Bool, signature: Data?) async throws -> SignRequest {
            answers.append((approve, signature))
            return try await wait { self.answerReply }
        }

        func checkContext() -> CheckContext {
            var c = core.context(pins: pins)
            c.keyBlobs["ssh-ca"] = core.loginBlob
            return c
        }
        func requestNumber(rk: String, id: String, now: Date) -> Int { 1 }
        func deniedMinutesAgo(_ review: Review, now: Date) -> Int? { nil }
        func denied(_ review: Review, at now: Date) { denials.append(review) }
        func log(_ entry: HistoryEntry) { entries.append(entry) }
        var approvals: [(id: String, until: Date?)] = []
        func approved(_ r: SignRequest, _ review: Review, relay: Relay, accessUntil: Date?) { approvals.append((r.id, accessUntil)) }

        /// The end of each sleep that runs now, and how many sleepers woke up and did not sleep again yet.
        private var sleeps: [Int: Int] = [:], lastSleep = 0, awake = 0

        /// Lets the time pass, and everything that is due run.
        func pass(_ s: TimeInterval) async {
            if sleeps.isEmpty { await until(20) { !self.sleeps.isEmpty } }
            for _ in 0..<Int((s * 10).rounded()) {
                tenths += 1
                await yields()
                // On a busy machine, a sleeper can need more time to wake up and to do its work.
                await until(200) { self.awake == 0 && !self.sleeps.values.contains { $0 <= self.tenths } }
                awake = 0
            }
        }

        private func yields() async { for _ in 0..<30 { await Task.yield() } }

        func run() async {
            await yields()
            // Another thread takes part in each call from the controller.
            try? await Task.sleep(nanoseconds: 200_000)
            await yields()
        }

        /// Waits for `isDone`. First it only gives way, then it sleeps, at most `tries` milliseconds.
        private func until(_ tries: Int, _ isDone: () -> Bool) async {
            for _ in 0..<300 where !isDone() { await Task.yield() }
            for _ in 0..<tries where !isDone() { try? await Task.sleep(nanoseconds: 1_000_000) }
        }

        func sleep(_ s: TimeInterval) async throws {
            let end = tenths + Int((s * 10).rounded())
            awake = max(awake - 1, 0)
            lastSleep += 1
            let id = lastSleep
            sleeps[id] = end
            defer { sleeps[id] = nil }
            while tenths < end {
                if stopped { throw CancellationError() }
                try Task.checkCancellation()
                await Task.yield()
            }
            awake += 1
        }

        // MARK: Requests

        /// 48 s are left at the start.
        func login(_ change: (inout SignRequest) -> Void = { _ in }) -> SignRequest {
            var r = base
            change(&r)
            return r
        }

        /// Made once: each host signature is different.
        private lazy var base: SignRequest = {
            var r = core.request(key: "login", data: core.userAuth(session: checks.session, hostbound: core.hostBlob),
                                 publicKey: core.loginBlob, binds: [core.bind(session: checks.session)], expires: 1_048)
            r.created = 988
            return r
        }()

        func ended(_ state: String, _ result: String? = nil) -> SignRequest {
            login { $0.state = state; $0.result = result }
        }

        func access() -> SignRequest {
            var r = core.request(key: "ssh-ca", data: core.hostBlob, publicKey: core.loginBlob, expires: 1_048)
            r.created = 988
            return r
        }

        func trustHost() { pins = [try! SSHPublicKey(blob: core.hostBlob).fingerprint: "web-01"] }

        func controller(_ cached: SignRequest? = nil) -> RequestController {
            RequestController(relay: core.relay, requestID: CoreTests.requestID, cached: cached,
                              services: RequestServices(relay: self, newAttempt: { [unowned self] in
                                  let a = Attempt()
                                  attempts.append(a)
                                  return a
                              }, store: self, haptic: { [unowned self] in haptics.append($0) },
                              now: { [unowned self] in now }, sleep: { [unowned self] in try await sleep($0) }),
                              words: .iPhone)
        }

        /// A login to a trusted host, and the buttons work.
        func ready(_ r: SignRequest? = nil) async -> RequestController {
            trustHost()
            reply = .success(r ?? login())
            let c = controller()
            c.appeared()
            await pass(1.4)
            return c
        }

        var results: [HistoryEntry.Result] {
            entries.compactMap { if case .request(let r) = $0.content { return r.result } else { return nil } }
        }
    }

    @MainActor final class Attempt: SigningAttempt {
        let waiting = RequestPhase.Waiting.biometry
        var result: Result<Data, Error>?
        var duration: Int?
        private let lock = NSLock()
        nonisolated(unsafe) private var _invalid = false
        nonisolated var isInvalid: Bool { lock.withLock { _invalid } }

        /// Like the system, it can give a signature after `invalidate()` too.
        func sign(_ r: SignRequest, review: Review, relay: Relay, duration: Int?) async throws -> Data {
            self.duration = duration
            while true {
                if let result { return try result.get() }
                try await Task.sleep(nanoseconds: 1)
            }
        }

        nonisolated func invalidate() { lock.withLock { _invalid = true } }

        func finish(_ r: Result<Data, Error>, _ w: World) async {
            result = r
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 1_000_000)
                await w.run()
            }
        }
    }

    private var world: World!
    private let signature = Data("signature".utf8)

    override func setUp() async throws { world = World() }
    override func tearDown() async throws { world.stopped = true }

    private static func unreachable(_ code: URLError.Code = .timedOut) -> RelayError {
        var e = RelayError("Cannot reach build-vm")
        e.unreachable = true
        e.network = code
        e.waited = 5
        return e
    }

    private var noNetwork: Reply { .failure(Self.unreachable()) }

    private func words(_ c: RequestController) -> String? {
        c.card.footer.result.map { [$0.words.fact, $0.words.sentence].compactMap { $0 }.joined(separator: " | ") }
    }

    // MARK: Under another sheet

    func testACardUnderASheetDoesNotClose() async {
        let c = await world.ready()
        var closed = false
        c.onFinished = { closed = true }
        c.isCovered = true
        world.reply = .success(world.ended("failed", "approved on mac-desk"))
        await world.pass(8)
        XCTAssertEqual(c.phase, .elsewhere(.approve, on: "mac-desk"))
        XCTAssertFalse(closed)
        c.isCovered = false
        await world.pass(0.4)
        XCTAssertTrue(closed)
    }

    func testTheButtonsWaitAgainAfterASheet() async {
        let c = await world.ready()
        XCTAssertEqual(c.phase, .ready)
        c.isCovered = true
        c.isCovered = false
        XCTAssertEqual(c.phase, .notReady)
        await world.pass(1.4)
        XCTAssertEqual(c.phase, .ready)
    }

    // MARK: The table

    enum Step { case approve, deny }

    /// Each answer of the relay gives one phase, one text, one history entry and one haptic.
    func testWhatTheRelaySaysIsWhatTheCardSays() async {
        let w = World()
        defer { w.stopped = true }
        func conflict(_ r: SignRequest?) -> Reply { .failure(RelayError("HTTP 409", status: 409, current: r)) }
        func refused(_ text: String, _ status: Int = 400) -> Reply { .failure(RelayError(text, status: status)) }
        let lost = noNetwork
        let unsigned: Reply = { var e = RelayError("x", status: 502); e.unsigned = true; return .failure(e) }()
        struct Row {
            var name: String, step: Step, answer: Reply, phase: RequestPhase, words: String
            var log: [HistoryEntry.Result], haptic: [RequestHaptic]
        }
        let notConfirmed = "Signed, but not confirmed | build-vm did not reply. It may have the signature."
        let notSent = "Your Deny did not reach build-vm | The request can still be open. 47 s left"
        let rows: [Row] = [
            Row(name: "approved", step: .approve, answer: .success(w.ended("approved")), phase: .approved,
                words: "Approved", log: [.approved], haptic: [.success]),
            Row(name: "approve, 409 approved", step: .approve, answer: conflict(w.ended("approved")), phase: .approved,
                words: "Approved", log: [.approved], haptic: [.success]),
            Row(name: "approve, 409 approved elsewhere", step: .approve, answer: conflict(w.ended("failed", "approved on mac-desk")),
                phase: .elsewhere(.approve, on: "mac-desk"), words: "Approved on mac-desk", log: [.approvedOn("mac-desk")], haptic: []),
            Row(name: "approve, 409 denied elsewhere", step: .approve, answer: conflict(w.ended("failed", "denied on mac-desk")),
                phase: .elsewhere(.deny, on: "mac-desk"), words: "Denied on mac-desk", log: [.deniedOn("mac-desk")], haptic: []),
            Row(name: "approve, 409 expired", step: .approve, answer: conflict(w.ended("expired")), phase: .notConfirmed(timeOver: true),
                words: "Signed, but not confirmed | The time is over. The signature may have been used.", log: [.notConfirmed], haptic: []),
            Row(name: "approve, 409 key removed", step: .approve, answer: conflict(w.ended("failed", "key removed")), phase: .ended(.keyRemoved),
                words: "Ended. The key was removed.", log: [.ended], haptic: []),
            Row(name: "approve, 409 unreadable", step: .approve, answer: conflict(nil), phase: .notConfirmed(timeOver: false),
                words: notConfirmed, log: [], haptic: [.error]),
            Row(name: "approve, still pending", step: .approve, answer: .success(w.login()), phase: .notConfirmed(timeOver: false),
                words: notConfirmed, log: [], haptic: [.error]),
            Row(name: "approve, no reply", step: .approve, answer: lost, phase: .notConfirmed(timeOver: false),
                words: notConfirmed, log: [], haptic: [.error]),
            Row(name: "approve, unsigned reply", step: .approve, answer: unsigned, phase: .notConfirmed(timeOver: false),
                words: notConfirmed, log: [], haptic: [.error]),
            Row(name: "approve, status that nobody signed", step: .approve, answer: refused("HTTP 400"), phase: .notConfirmed(timeOver: false),
                words: notConfirmed, log: [], haptic: [.error]),
            Row(name: "approve, other content", step: .approve, answer: .success(w.login { $0.state = "approved"; $0.remote = "x" }),
                phase: .notConfirmed(timeOver: false), words: notConfirmed, log: [], haptic: [.error]),
            Row(name: "approve, bad signature", step: .approve, answer: refused("bad signature"), phase: .signFailed(.notAccepted),
                words: "build-vm did not accept the signature | Compare the versions in Settings, Versions. Then try again.", log: [], haptic: [.error]),
            Row(name: "approve, not paired any more", step: .approve, answer: refused("unauthorized", 401),
                phase: .signFailed(.other("build-vm no longer knows this device. Pair it again.")),
                words: "Signing failed | build-vm no longer knows this device. Pair it again.", log: [], haptic: [.error]),
            Row(name: "approve, 404", step: .approve, answer: refused("not found", 404), phase: .ended(.gone),
                words: "This request is gone.", log: [.ended], haptic: []),
            Row(name: "denied", step: .deny, answer: .success(w.ended("denied")), phase: .denied,
                words: "Denied. Nothing was signed.", log: [.denied], haptic: [.light]),
            Row(name: "deny, 409 denied", step: .deny, answer: conflict(w.ended("denied")), phase: .denied,
                words: "Denied. Nothing was signed.", log: [.denied], haptic: [.light]),
            Row(name: "deny, 409 approved here", step: .deny, answer: conflict(w.ended("approved")), phase: .tooLate(by: nil),
                words: "Too late: approved on this iPhone | The signature was already sent.", log: [.approved], haptic: [.warning]),
            Row(name: "deny, 409 approved elsewhere", step: .deny, answer: conflict(w.ended("failed", "approved on mac-desk")),
                phase: .tooLate(by: "mac-desk"), words: "Too late: approved on mac-desk | The signature was already sent.",
                log: [.approvedOn("mac-desk")], haptic: [.warning]),
            Row(name: "deny, 409 denied elsewhere", step: .deny, answer: conflict(w.ended("failed", "denied on mac-desk")),
                phase: .elsewhere(.deny, on: "mac-desk"), words: "Denied on mac-desk", log: [.deniedOn("mac-desk")], haptic: []),
            Row(name: "deny, 409 expired", step: .deny, answer: conflict(w.ended("expired")), phase: .expired,
                words: "Expired. Nothing was signed. | Ask the agent to try again.", log: [.expired], haptic: []),
            Row(name: "deny, 409 unreadable", step: .deny, answer: conflict(nil), phase: .timeUp(gaveUp: false),
                words: "The time is over | Asking build-vm how it ended.", log: [], haptic: []),
            Row(name: "deny, 404", step: .deny, answer: refused("not found", 404), phase: .ended(.gone),
                words: "This request is gone.", log: [.ended], haptic: []),
            Row(name: "deny, no network", step: .deny, answer: lost, phase: .denyNotSent, words: notSent, log: [], haptic: [.warning]),
            Row(name: "deny, unsigned reply", step: .deny, answer: unsigned, phase: .denyNotSent, words: notSent, log: [], haptic: [.warning]),
            Row(name: "deny, still pending", step: .deny, answer: .success(w.login()), phase: .denyNotSent, words: notSent, log: [], haptic: [.warning]),
        ]
        for row in rows {
            let w = World()
            defer { w.stopped = true }
            // The hosts of the two worlds have other keys, so take the request of this row's world.
            func own(_ r: SignRequest) -> SignRequest {
                w.login { $0.state = r.state; $0.result = r.result; $0.remote = r.remote }
            }
            switch row.answer {
            case .success(let r): w.answerReply = .success(own(r))
            case .failure(var e as RelayError):
                e.current = e.current.map(own)
                w.answerReply = .failure(e)
            case .failure(let e): w.answerReply = .failure(e)
            }
            let c = await w.ready()
            XCTAssertEqual(c.phase, .ready, row.name)
            // No later call may change the phase of this row.
            w.reply = nil
            if row.step == .approve {
                c.perform(.approve)
                await w.attempts[0].finish(.success(signature), w)
            } else {
                c.perform(.deny)
                await w.run()
            }
            XCTAssertEqual(c.phase, row.phase, row.name)
            XCTAssertEqual(words(c), row.words, row.name)
            XCTAssertEqual(w.results, row.log, row.name)
            XCTAssertEqual(w.haptics, row.haptic, row.name)
            XCTAssertNil(c.card.approve, row.name)
            XCTAssertEqual(w.answers.count, 1, row.name)
            XCTAssertEqual(w.denials.count, row.phase == .denied ? 1 : 0, row.name)
            c.disappeared()
        }
    }

    // MARK: Loading

    func testAFailedLoadSaysWhyAndTriesAgain() async {
        world.reply = noNetwork
        let c = world.controller()
        XCTAssertEqual(c.phase, .loading)
        c.appeared()
        await world.pass(0.4)
        XCTAssertEqual(c.phase, .loadFailed(.noAnswer(after: 5)))
        XCTAssertEqual(words(c), "Cannot reach build-vm | No answer in 5 seconds. The request can still be open.")
        XCTAssertEqual(c.card.footer.buttons.map(\.action), [.tryAgain])
        await world.pass(3)
        XCTAssertEqual(world.fetches.count, 2)
        world.reply = .success(world.login())
        c.perform(.tryAgain)
        await world.run()
        XCTAssertEqual(c.phase, .notReady)
        XCTAssertEqual(world.entries, [])
    }

    /// The refusal stays, and nothing of the other request shows.
    func testAnotherRequestIsRefusedForGood() async {
        world.reply = .success(world.login { $0.id = Data(repeating: 1, count: 16).base64URL })
        let c = world.controller()
        c.appeared()
        await world.pass(10)
        XCTAssertEqual(c.phase, .refused)
        XCTAssertEqual(c.review?.refusal, .anotherRequest)
        XCTAssertNil(c.request)
        XCTAssertNil(c.card.act)
        XCTAssertEqual(c.card.footer.buttons.map(\.action), [.close])
        XCTAssertEqual(world.fetches.count, 1)
        c.deny()
        XCTAssertEqual(world.answers.count, 0)
    }

    /// An old banner opens a request that ended long ago. That is no news.
    func testAnEndedRequestShowsItsEndAndLogsNothing() async {
        world.trustHost()
        world.reply = .success(world.ended("failed", "approved on mac-desk"))
        let c = world.controller()
        c.appeared()
        await world.pass(0.4)
        XCTAssertEqual(c.phase, .elsewhere(.approve, on: "mac-desk"))
        XCTAssertEqual(world.entries, [])
        XCTAssertEqual(world.haptics, [])
    }

    // MARK: The wait

    func testTheWaitStartsWhenTheCardIsOnTheScreen() async {
        world.trustHost()
        world.reply = .success(world.login())
        let c = world.controller(world.login())
        c.start()
        await world.pass(5)
        XCTAssertEqual(c.phase, .notReady)
        XCTAssertEqual(c.card.approve?.isReady, false)
        c.appeared()
        await world.pass(0.9)
        c.approve()
        XCTAssertEqual(c.phase, .notReady)
        XCTAssertEqual(world.attempts.count, 0)
        await world.pass(0.3)
        XCTAssertEqual(c.phase, .ready)
        c.cameBack()
        XCTAssertEqual(c.phase, .notReady)
        await world.pass(1.2)
        XCTAssertEqual(c.phase, .ready)
    }

    func testANewTimeWaitsAgainAndASwitchDoesNot() async {
        let c = await world.ready(world.access())
        XCTAssertEqual(c.card.approve?.text, "Approve for 15 min")
        c.pick(4 * 3600)
        XCTAssertEqual(c.phase, .notReady)
        XCTAssertEqual(world.haptics, [.selection])
        await world.pass(1.2)
        XCTAssertEqual(c.phase, .ready)
        c.approve()
        XCTAssertEqual(world.attempts.count, 0, "the switch is off")
        c.set(.access4h, true)
        XCTAssertEqual(c.phase, .ready)
        c.approve()
        await world.run()
        XCTAssertEqual(c.phase, .waitingForOwner(.biometry))
        XCTAssertEqual(world.attempts.first?.duration, 4 * 3600)
        c.pick(8 * 3600)
        c.set(.access4h, false)
        XCTAssertEqual(c.choices.time, 4 * 3600, "nothing changes under the prompt")
        XCTAssertTrue(c.choices.switches.contains(.access4h))
    }

    func testTrustRunsTheChecksAndTheWaitAgain() async {
        world.reply = .success(world.login())
        let c = world.controller()
        c.appeared()
        await world.pass(1.4)
        XCTAssertEqual(c.card.act?.lines.first, "Log in to an unknown host")
        c.recheck()
        XCTAssertEqual(c.phase, .ready, "nothing changed")
        world.trustHost()
        c.recheck()
        XCTAssertEqual(c.phase, .notReady)
        XCTAssertEqual(c.card.act?.lines.first, "Log in to web-01")
        XCTAssertEqual(c.card.checked.first { $0.label == "Host" }?.second, "You trusted this key now")
        XCTAssertEqual(world.answers.count, 0)
    }

    // MARK: Refresh

    func testRefreshNeverOverlaps() async {
        let c = await world.ready()
        XCTAssertEqual(world.fetches.count, 1)
        world.reply = nil
        await world.pass(20)
        XCTAssertEqual(world.fetches.count, 2)
        XCTAssertEqual(world.mostRunning, 1)
        world.reply = .success(world.login())
        await world.pass(6.4)
        XCTAssertEqual(world.fetches.count, 4)
        XCTAssertEqual(world.mostRunning, 1)
        XCTAssertEqual(c.phase, .ready)
        world.reply = .success(world.ended("failed", "denied on mac-desk"))
        await world.pass(3.2)
        XCTAssertEqual(c.phase, .elsewhere(.deny, on: "mac-desk"))
        await world.pass(1)
        let count = world.fetches.count
        await world.pass(10)
        XCTAssertEqual(world.fetches.count, count, "an ended request is not asked again")
    }

    func testNoRefreshWhileTheOwnerIsAskedOrAnAnswerIsOnItsWay() async {
        let c = await world.ready()
        let count = world.fetches.count
        c.approve()
        await world.pass(10)
        XCTAssertEqual(c.phase, .waitingForOwner(.biometry))
        XCTAssertEqual(world.fetches.count, count)
        await world.attempts[0].finish(.success(signature), world)
        XCTAssertEqual(c.phase, .sending(.approve))
        await world.pass(10)
        XCTAssertEqual(c.phase, .sending(.approve))
        XCTAssertEqual(world.fetches.count, count)

        let w = World()
        defer { w.stopped = true }
        let d = await w.ready()
        d.deny()
        await w.pass(10)
        XCTAssertEqual(d.phase, .sending(.deny))
        XCTAssertEqual(words(d), "Sending your Deny")
        XCTAssertEqual(w.fetches.count, 1)
    }

    func testAChangedRequestIsRefused() async {
        let changes: [(inout SignRequest) -> Void] = [
            { $0.remote = "https://example.com/other.git" }, { $0.others = ["mac-desk"] }, { $0.expires += 1 }, { $0.id = "x" },
            { $0.caller?.cwd = "/tmp" },
        ]
        for (i, change) in changes.enumerated() {
            let w = World()
            defer { w.stopped = true }
            let c = await w.ready()
            w.reply = .success(w.login(change))
            await w.pass(3.2)
            XCTAssertEqual(c.phase, .changed, "\(i)")
            XCTAssertEqual(c.card.notices.map(\.fact), ["Refused: the request changed"], "\(i)")
            XCTAssertEqual(c.card.footer.buttons.map(\.action), [.deny], "\(i)")
            XCTAssertEqual(w.results, [.refused], "\(i)")
            // The first content does not bring Approve back.
            w.reply = .success(w.login())
            await w.pass(6)
            XCTAssertEqual(c.phase, .changed, "\(i)")
        }
    }

    /// A refresh that was on its way when the owner tapped Approve.
    func testAChangeUnderThePromptTakesItAway() async {
        let c = await world.ready()
        world.reply = nil
        await world.pass(3)
        c.approve()
        await world.run()
        world.reply = .success(world.login { $0.remote = "x" })
        await world.pass(0.1)
        XCTAssertEqual(c.phase, .changed)
        XCTAssertTrue(world.attempts[0].isInvalid)
        await world.attempts[0].finish(.success(signature), world)
        XCTAssertEqual(world.answers.count, 0)
    }

    // MARK: Signing

    func testACancelGoesBackInSilence() async {
        let c = await world.ready()
        c.approve()
        await world.attempts[0].finish(.failure(KeyError(system: LAError(.userCancel))), world)
        XCTAssertEqual(c.phase, .notReady)
        XCTAssertNil(c.card.footer.result)
        XCTAssertEqual(world.haptics, [])
        await world.pass(1.2)
        XCTAssertEqual(c.phase, .ready)
        c.approve()
        XCTAssertEqual(world.attempts.count, 2, "each approval has its own prompt")
    }

    func testAFailedSignatureCanBeTriedAgain() async {
        let c = await world.ready()
        c.approve()
        var e = KeyError("raw")
        e.trouble = .lockout
        await world.attempts[0].finish(.failure(e), world)
        XCTAssertEqual(c.phase, .signFailed(.lockout))
        XCTAssertEqual(world.haptics, [.error])
        XCTAssertEqual(world.entries, [])
        c.perform(.tryAgain)
        XCTAssertEqual(c.phase, .waitingForOwner(.biometry))
        await world.attempts[1].finish(.failure(KeyError("odd")), world)
        XCTAssertEqual(words(c), "Signing failed | odd")
        XCTAssertEqual(world.answers.count, 0)
    }

    /// The prompt can give a signature after it was taken away. It must not leave this device.
    func testASignatureAfterInvalidateIsNeverSent() async {
        let ways: [(String, RequestPhase, (RequestController, World) async -> Void)] = [
            ("cancel", .notReady, { c, _ in c.perform(.cancel) }),
            ("closed", .notReady, { c, _ in c.disappeared() }),
            ("time", .timeUp(gaveUp: false), { _, w in w.reply = nil; await w.pass(47) }),
        ]
        for (name, phase, way) in ways {
            let w = World()
            defer { w.stopped = true }
            let c = await w.ready()
            c.approve()
            await w.run()
            XCTAssertFalse(w.attempts[0].isInvalid, name)
            await way(c, w)
            XCTAssertTrue(w.attempts[0].isInvalid, name)
            await w.attempts[0].finish(.success(signature), w)
            XCTAssertEqual(w.answers.count, 0, name)
            XCTAssertEqual(c.phase, phase, name)
        }
    }

    /// The old signature must not go out under a second prompt either.
    func testALateSignatureDoesNotAnswerForTheNextTry() async {
        let c = await world.ready()
        c.approve()
        await world.run()
        c.cancel()
        await world.pass(1.2)
        c.approve()
        await world.attempts[0].finish(.success(Data("old".utf8)), world)
        XCTAssertEqual(c.phase, .waitingForOwner(.biometry))
        XCTAssertEqual(world.answers.count, 0)
        await world.attempts[1].finish(.success(signature), world)
        XCTAssertEqual(world.answers.map(\.signature), [signature])
    }

    func testAClosedCardTakesItsPromptAway() async {
        var c: RequestController? = await world.ready()
        c?.approve()
        await world.run()
        c = nil
        await world.run()
        XCTAssertTrue(world.attempts[0].isInvalid)
    }

    // MARK: The end of the time

    func testNoAnswerWhenTheTimeIsOver() async {
        let c = await world.ready()
        world.reply = noNetwork
        await world.pass(46.4)
        XCTAssertEqual(c.phase, .ready)
        XCTAssertEqual(c.card.footer.time, "1 s left")
        let before = world.fetches.count
        await world.pass(0.4)
        XCTAssertEqual(c.phase, .timeUp(gaveUp: false))
        XCTAssertEqual(c.card.footer.buttons, [])
        XCTAssertEqual(words(c), "The time is over | Asking build-vm how it ended.")
        await world.pass(5)
        XCTAssertTrue((4...6).contains(world.fetches.count - before), "\(world.fetches.count - before) calls in 5 s")
        let quick = world.fetches.count
        await world.pass(29)
        XCTAssertTrue((8...10).contains(world.fetches.count - quick), "\(world.fetches.count - quick) calls in 29 s")
        XCTAssertEqual(world.entries, [])
        await world.pass(1.4)
        XCTAssertEqual(c.phase, .timeUp(gaveUp: true))
        XCTAssertEqual(words(c), "The time is over | build-vm did not say how it ended.")
        XCTAssertEqual(c.card.footer.buttons.map(\.action), [.close])
        XCTAssertEqual(world.results, [.notKnown])
        XCTAssertEqual(world.haptics, [])
    }

    /// A relay that never replies does not keep the card in the question.
    func testACallThatHangsDoesNotStopTheClock() async {
        let c = await world.ready()
        world.reply = nil
        await world.pass(47 + 35.4)
        XCTAssertEqual(c.phase, .timeUp(gaveUp: true))
        XCTAssertEqual(world.mostRunning, 1)
    }

    func testApprovedElsewhereInTheLastSecond() async {
        let c = await world.ready()
        world.reply = noNetwork
        await world.pass(47)
        XCTAssertEqual(c.phase, .timeUp(gaveUp: false))
        world.reply = .success(world.ended("failed", "approved on mac-desk"))
        await world.pass(1.4)
        XCTAssertEqual(c.phase, .elsewhere(.approve, on: "mac-desk"))
        XCTAssertEqual(words(c), "Approved on mac-desk")
        XCTAssertEqual(world.results, [.approvedOn("mac-desk")])
    }

    func testOnlyTheRelaySaysExpired() async {
        let c = await world.ready()
        await world.pass(46)
        world.reply = .success(world.ended("expired"))
        await world.pass(1.2)
        XCTAssertEqual(c.phase, .expired)
        XCTAssertEqual(world.results, [.expired])
    }

    /// A "still open" from before the end says nothing about the end.
    func testAnOldAnswerDoesNotBringTheButtonsBack() async {
        let c = await world.ready()
        await world.pass(43)
        world.reply = nil
        await world.pass(3.8)
        XCTAssertEqual(world.running, 1)
        XCTAssertEqual(c.phase, .timeUp(gaveUp: false))
        world.reply = .success(world.login())
        // Only the call that hung may end now. The next one gets no answer.
        while world.running > 0 { await Task.yield() }
        world.reply = nil
        await world.run()
        XCTAssertEqual(c.phase, .timeUp(gaveUp: false))
        await world.pass(1.4)
        XCTAssertEqual(world.running, 1, "it asks again")
    }

    /// The signature comes in the same moment as the end, before the next look at the clock.
    func testTheTimeIsOverDuringFaceID() async {
        let c = await world.ready()
        c.approve()
        await world.pass(46.5)
        XCTAssertEqual(c.phase, .waitingForOwner(.biometry))
        world.reply = nil
        world.tenths += 1
        world.attempts[0].result = .success(signature)
        for _ in 0..<20 { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(c.phase, .timeUp(gaveUp: false))
        XCTAssertTrue(world.attempts[0].isInvalid)
        XCTAssertEqual(world.answers.count, 0)
    }

    /// This device's clock is 10 minutes ahead. The relay's `Date` corrects it.
    func testAWrongClockDoesNotEndTheRequest() async {
        world.trustHost()
        let r = world.login { $0.created = 388; $0.expires = 448 }
        let c = world.controller(r)
        c.appeared()
        await world.run()
        world.clockAhead = 600
        world.reply = .success(r)
        await world.pass(0.4)
        XCTAssertEqual(c.phase, .notReady)
        await world.pass(1.2)
        XCTAssertEqual(c.phase, .ready)
        XCTAssertEqual(c.card.footer.time, "47 s left")
    }

    /// With no `Date`, or a false one, the request still gets the time that the relay gave it.
    func testAFalseDateDoesNotEndTheRequest() async {
        world.trustHost()
        let r = world.login { $0.created = 388; $0.expires = 448 }
        world.clockAhead = -5_000
        world.reply = .success(r)
        let c = world.controller()
        c.appeared()
        await world.pass(1.6)
        XCTAssertEqual(c.phase, .ready)
        await world.pass(60)
        guard case .timeUp = c.phase else { return XCTFail("\(c.phase)") }
    }

    // MARK: Sent, and no reply

    func testSentAndNeverConfirmed() async {
        world.answerReply = noNetwork
        let c = await world.ready()
        c.approve()
        await world.pass(0.2)
        world.reply = noNetwork
        await world.attempts[0].finish(.success(signature), world)
        XCTAssertEqual(c.phase, .notConfirmed(timeOver: false))
        XCTAssertEqual(c.card.footer.buttons.map(\.action), [.close, .checkAgain])
        let before = world.fetches.count
        await world.pass(9.4)
        XCTAssertTrue((3...4).contains(world.fetches.count - before))
        c.approve()
        c.deny()
        XCTAssertEqual(world.answers.count, 1)
        await world.pass(38)
        XCTAssertEqual(c.phase, .notConfirmed(timeOver: true))
        XCTAssertEqual(words(c), "Signed, but not confirmed | The time is over. The signature may have been used.")
        XCTAssertEqual(world.results, [.notConfirmed])
        XCTAssertFalse(world.haptics.contains(.success))
    }

    func testSentAndConfirmedLater() async {
        world.answerReply = noNetwork
        let c = await world.ready()
        c.approve()
        // "Still open" does not bring the buttons back.
        await world.attempts[0].finish(.success(signature), world)
        await world.pass(4)
        XCTAssertEqual(c.phase, .notConfirmed(timeOver: false))
        world.reply = .success(world.ended("approved"))
        c.perform(.checkAgain)
        await world.run()
        XCTAssertEqual(c.phase, .approved)
        XCTAssertEqual(world.results, [.approved])
        XCTAssertEqual(world.haptics, [.error, .success])
    }

    /// The card and the history have the ID that git makes from the text and this signature.
    func testTheIDOfTheSignedCommit() async throws {
        let payload = Data(world.checks.commit().utf8)
        var r = world.core.request(key: "git", data: world.core.sshsig(hash: Data(SHA512.hash(data: payload))), publicKey: world.core.gitBlob,
                                   payload: payload, expires: 1_048)
        r.created = 988
        var done = r
        done.state = "approved"
        world.answerReply = .success(done)
        let c = await world.ready(r)
        XCTAssertNil(c.card.footer.result)
        c.approve()
        await world.attempts[0].finish(.success(signature), world)
        XCTAssertEqual(c.phase, .approved)
        let id = try XCTUnwrap(GitObjectID.signed(payload: payload, publicKey: world.core.gitBlob, signature: signature))
        XCTAssertEqual(c.card.footer.result?.words.sentence, "The commit is signed.\nCommit \(id.prefix(10))")
        guard case .request(let q)? = world.entries.first?.content else { return XCTFail("no entry") }
        XCTAssertEqual(q.signedRow, CheckedRow("Commit", id, mono: true))
        XCTAssertTrue(CardText.export(world.entries).contains("  Commit: \(id)\n"))
    }

    /// After the signature is out, "expired" cannot mean "nothing was signed".
    func testSentAndThenExpired() async {
        world.answerReply = noNetwork
        let c = await world.ready()
        c.approve()
        world.reply = .success(world.ended("expired"))
        await world.attempts[0].finish(.success(signature), world)
        await world.pass(0.4)
        XCTAssertEqual(c.phase, .notConfirmed(timeOver: true))
        XCTAssertEqual(world.results, [.notConfirmed])
    }

    func testACardThatClosesKeepsTheOpenSignatureInTheHistory() async {
        world.answerReply = noNetwork
        let c = await world.ready()
        world.reply = noNetwork
        c.approve()
        await world.attempts[0].finish(.success(signature), world)
        c.disappeared()
        XCTAssertEqual(world.results, [.notConfirmed])
    }

    // MARK: Deny

    /// Nothing offers Approve after a Deny, also when the relay says that the request is open.
    func testADenyThatDidNotArriveCanBeSentAgain() async {
        world.answerReply = noNetwork
        let c = await world.ready()
        c.deny()
        await world.pass(4)
        XCTAssertEqual(c.phase, .denyNotSent)
        XCTAssertEqual(c.card.footer.buttons.map(\.action), [.denyAgain])
        await world.pass(45)
        XCTAssertNil(c.card.approve)
        XCTAssertNotEqual(c.phase, .notReady)

        let w = World()
        defer { w.stopped = true }
        w.answerReply = noNetwork
        let d = await w.ready()
        d.deny()
        await w.run()
        w.answerReply = .success(w.ended("denied"))
        d.perform(.denyAgain)
        await w.run()
        XCTAssertEqual(d.phase, .denied)
        XCTAssertEqual(w.results, [.denied])
        XCTAssertEqual(w.denials.count, 1)
    }

    func testDenyWorksAtOnceAndOnARefusedRequest() async {
        world.reply = .success(world.login { $0.binds = [] })
        world.answerReply = .success(world.login { $0.binds = []; $0.state = "denied" })
        let c = world.controller()
        c.appeared()
        await world.pass(0.2)
        XCTAssertEqual(c.phase, .refused)
        c.deny()
        await world.run()
        XCTAssertEqual(c.phase, .denied)
        XCTAssertEqual(world.answers.map(\.approve), [false])
    }

    // MARK: Closing

    func testAFinishedCardClosesOnceAndOnlyWhenItMay() async {
        for voiceOver in [false, true] {
            let w = World()
            defer { w.stopped = true }
            w.answerReply = .success(w.ended("denied"))
            let c = await w.ready()
            var closed = 0
            c.onFinished = { closed += 1 }
            c.voiceOver = voiceOver
            c.deny()
            await w.pass(3.8)
            XCTAssertEqual(closed, 0)
            await w.pass(5)
            XCTAssertEqual(closed, voiceOver ? 0 : 1)
            c.perform(.close)
            c.perform(.close)
            XCTAssertEqual(closed, 1)
        }
    }

    // MARK: SSH access

    func testTheEndTimeComesFromTheCertificate() async throws {
        for subject in [world.core.hostBlob, world.core.gitBlob] {
            let cert = try SSHCertificate.build(.init(subject: subject, caKey: world.core.loginBlob, serial: 1, keyID: "k", principal: "p",
                                                      validAfter: 5, validBefore: 1_900)) { _ in Data("s".utf8) }
            XCTAssertEqual(SSHCertificate.end(of: cert), Date(timeIntervalSince1970: 1_900))
            XCTAssertNil(SSHCertificate.end(of: cert.prefix(60)))
            guard subject == world.core.hostBlob else { continue }
            let c = await world.ready(world.access())
            var after = world.access()
            after.state = "approved"
            world.answerReply = .success(after)
            c.approve()
            await world.attempts[0].finish(.success(cert), world)
            XCTAssertEqual(c.phase, .approved)
            XCTAssertEqual(c.card.footer.result?.words.sentence?.hasPrefix("New logins until "), true)
            guard case .request(let r)? = world.entries.first?.content else { return XCTFail() }
            XCTAssertEqual(r.granted, 15 * 60)
            XCTAssertEqual(world.approvals.map(\.until), [Date(timeIntervalSince1970: 1_900)])
        }
    }

    /// Only a confirmed approval of this device counts as one.
    func testWhatCountsAsApproved() async {
        world.answerReply = .success(world.ended("approved"))
        var c = await world.ready()
        c.approve()
        await world.attempts[0].finish(.success(signature), world)
        XCTAssertEqual(world.approvals.map(\.id), [CoreTests.requestID])
        XCTAssertNil(world.approvals[0].until, "a login gives no access")
        for r in [world.ended("failed", "approved on mac"), world.ended("approved"), world.ended("denied"), world.ended("expired")] {
            c = await world.ready()
            world.reply = .success(r)
            await world.pass(4)
            XCTAssertTrue(c.phase.isEnd)
        }
        XCTAssertEqual(world.approvals.count, 1)
    }

    /// The real store keeps the access, and that the host named its key.
    func testTheStoreAfterAnApproval() throws {
        Store.testDefaults = try XCTUnwrap(MemoryDefaults(suiteName: nil))
        defer { Store.testDefaults = nil }
        world.trustHost()
        let r = world.login(), relay = world.core.relay, fp = world.pins.keys.first!
        try Store.trust(fp, as: "web-01", relay: "build-vm")
        let v = Checks.content(r, relay: relay, context: world.checkContext())
        XCTAssertEqual(v.status, .approvable)
        XCTAssertNil(Store.hosts.info[fp]?.namedHostKey)
        let end = Date().addingTimeInterval(900)
        SharedStore().approved(r, v, relay: relay, accessUntil: nil)
        XCTAssertEqual(Store.hosts.info[fp]?.namedHostKey, true)
        XCTAssertEqual(Store.openAccess(), [])
        SharedStore().approved(r, v, relay: relay, accessUntil: end)
        XCTAssertEqual(Store.openAccess(), [OpenAccess(id: r.id, relay: "build-vm", rk: relay.rk, key: "login", until: end)])
    }
}
