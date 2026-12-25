#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import Foundation

/// The real controller of a card, with an invented relay and a clock that soon stands still. It signs
/// and sends nothing, and asks no keychain.
@MainActor
public final class SampleController: RequestRelay, RequestStore, SigningAttempt {
    public enum Kind { case commit, unknownHost }

    private let request: SignRequest
    private let start = Date()
    private init(_ r: SignRequest) { request = r }

    public static func make(_ kind: Kind, waiting: Int = 0) -> RequestController {
        let r = kind == .commit ? SampleRequest.gitRequest(SampleRequest.commitText(GitCardSamples.message))
            : SampleRequest.loginRequest(user: "root", command: "ssh root@db-02")
        let me = SampleController(r)
        // The buttons work after 1 s of this clock, which takes 1/20 s here. Then the time stands still.
        let c = RequestController(relay: SampleRequest.relay, requestID: r.id, cached: r, services: RequestServices(
            relay: me, newAttempt: { me }, store: me, now: { Sample.now.addingTimeInterval(min(1.4, Date().timeIntervalSince(me.start) * 20)) },
            sleep: { try await Task.sleep(for: .seconds($0 / 20)) }), words: .iPhone)
        c.waiting = waiting
        return c
    }

    /// The host key of the unknown login. `pins`: the names that the owner trusts already.
    public static func hostKey(pins: [String] = []) -> HostKeyToTrust {
        let v = SampleRequest.login(nil, user: "root", command: "ssh root@db-02")
        let known = Dictionary(uniqueKeysWithValues: pins.enumerated().map { (SampleRequest.fingerprint(UInt8(20 + $0)), $1) })
        return HostKeyToTrust(v, pins: known)!
    }

    public nonisolated static var otherFingerprint: String { SampleRequest.fingerprint(9) }

    // MARK: Nothing happens

    public var clockAhead: TimeInterval? { nil }
    public func fetch(_ id: String) async throws -> SignRequest { request }
    public func answer(_ id: String, approve: Bool, signature: Data?) async throws -> SignRequest { request }
    public func checkContext() -> CheckContext { SampleRequest.context(request) }
    public func requestNumber(rk: String, id: String, now: Date) -> Int { 1 }
    public func deniedMinutesAgo(_ review: Review, now: Date) -> Int? { nil }
    public func denied(_ review: Review, at now: Date) {}
    public func approved(_ r: SignRequest, _ review: Review, relay: Relay, accessUntil: Date?) {}
    public func log(_ entry: HistoryEntry) {}
    public let waiting = RequestPhase.Waiting.biometry
    public func sign(_ r: SignRequest, review: Review, relay: Relay, duration: Int?) async throws -> Data { throw KeyError("This is a sample.") }
    public nonisolated func invalidate() {}
}
#endif
