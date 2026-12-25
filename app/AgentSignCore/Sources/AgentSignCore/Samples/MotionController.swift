#if DEBUG && targetEnvironment(simulator)
import Foundation

/// The real controller of a card with a relay and a key that answer after a moment, on a clock that runs. For a
/// recording: each answer has its mark. It signs with no key and asks no network.
@MainActor
public final class MotionController: RequestRelay, RequestStore, SigningAttempt {
    public enum End { case approves, denies, refuses }

    private var request: SignRequest
    private let run: MotionRun
    private let end: End
    private let delay: TimeInterval
    private let began = Date()

    private init(_ r: SignRequest, _ run: MotionRun, _ end: End, _ delay: TimeInterval) { (request, self.run, self.end, self.delay) = (r, run, end, delay) }

    /// `delay`: until the relay answers.
    public static func make(_ kind: SampleController.Kind, _ run: MotionRun, _ end: End = .approves, id: UInt8 = 3, delay: TimeInterval = 0.5) -> RequestController {
        var r = SampleController.request(kind)
        r.id = Data(repeating: id, count: 16).base64URL
        let me = MotionController(r, run, end, delay)
        return RequestController(relay: SampleController.relay, requestID: r.id, cached: r, services: RequestServices(
            relay: me, newAttempt: { me }, store: me, haptic: { run.mark("haptic \($0)") },
            now: { Sample.now.addingTimeInterval(Date().timeIntervalSince(me.began)) }), words: .iPhone)
    }

    /// The items of a notification that got two requests.
    public static func cards(_ run: MotionRun, second: Bool = true) -> (NotificationCards, addSecond: () -> Void) {
        let cards = NotificationCards(make: { $0.rid == "1" ? make(.commit, run) : make(.unknownHost, run, id: 4) }, removeBanner: { _ in }, close: {}, now: { Sample.now })
        func add(_ id: String) { cards.add(.init(notification: id, relay: SampleController.relay, rid: id)) }
        add("1")
        if second { add("2") }
        return (cards, { add("2") })
    }

    public var clockAhead: TimeInterval? { nil }
    public func fetch(_ id: String) async throws -> SignRequest { request }
    public func answer(_ id: String, approve: Bool, signature: Data?) async throws -> SignRequest {
        run.mark("sent")
        try await Task.sleep(for: .seconds(delay))
        run.mark("relay: \(end)")
        if end == .refuses { throw RelayError("The relay does not take it.", status: 403) }
        request.state = approve ? "approved" : "denied"
        return request
    }

    public let waiting = RequestPhase.Waiting.biometry
    public func sign(_ r: SignRequest, review: Review, relay: Relay, duration: Int?) async throws -> Data {
        try await Task.sleep(for: .seconds(0.4))
        return Data("sample".utf8)
    }
    public nonisolated func invalidate() {}
    public func checkContext() -> CheckContext { SampleRequest.context(request) }
    public func requestNumber(rk: String, id: String, now: Date) -> Int { 1 }
    public func deniedMinutesAgo(_ review: Review, now: Date) -> Int? { nil }
    public func denied(_ review: Review, at now: Date) {}
    public func approved(_ r: SignRequest, _ review: Review, relay: Relay, accessUntil: Date?) {}
    public func log(_ entry: HistoryEntry) {}
}
#endif
