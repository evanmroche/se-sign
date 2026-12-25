#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import Foundation

/// The real controller of a card, with an invented relay. Its clock stands still once the buttons work. It signs
/// and sends nothing, and asks no keychain.
@MainActor
public final class SampleController: RequestRelay, RequestStore, SigningAttempt {
    /// The raw value stands in a push for a test of the notification card: `"sample": "commit"`.
    public enum Kind: String { case commit, unknownHost, forwarded, access, longSubject, refused }

    private let request: SignRequest
    private var clock = Sample.now
    private weak var controller: RequestController?
    private init(_ r: SignRequest) { request = r }

    public static func make(_ kind: Kind, waiting: Int = 0) -> RequestController {
        let r = request(kind)
        let me = SampleController(r)
        let c = RequestController(relay: relay, requestID: r.id, cached: r, services: RequestServices(
            relay: me, newAttempt: { me }, store: me, now: { me.clock }, sleep: { try await me.sleep($0) }), words: .iPhone)
        me.controller = c
        c.waiting = waiting
        return c
    }

    /// Twenty times as fast as the real time.
    private func sleep(_ s: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(s / 20))
        if controller?.phase != .ready { clock += s }
    }

    private static func request(_ kind: Kind) -> SignRequest {
        switch kind {
        case .commit: return SampleRequest.gitRequest(SampleRequest.commitText(GitCardSamples.message))
        case .longSubject: return SampleRequest.gitRequest(SampleRequest.commitText(GitCardSamples.longSubject))
        case .refused: return SampleRequest.gitRequest(SampleRequest.commitText(GitCardSamples.message), namespace: "file")
        case .unknownHost: return SampleRequest.loginRequest(user: "root", command: "ssh root@db-02")
        case .forwarded: return SampleRequest.loginRequest(user: "root", command: "ssh root@db-02", forwarded: true)
        case .access: return SampleRequest.request("ssh-ca", SampleRequest.hostKey(6))
        }
    }

    public static var relay: Relay { SampleRequest.relay }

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
