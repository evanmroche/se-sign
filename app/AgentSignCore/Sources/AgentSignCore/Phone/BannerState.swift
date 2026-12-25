import Foundation

/// The banners of one relay on this iPhone.
public enum BannerState: Equatable, Sendable {
    /// The owner was not asked yet.
    case notAsked
    case on
    case off
    /// The relay cannot send any to this copy of the app.
    case notPossible
    /// They are on, and the relay does not have the push address.
    case noAddress
    /// The relay says that the last one did not go out.
    case failing

    /// The owner wants them, and the relay can send them.
    public var isWanted: Bool { self == .on || self == .noAddress || self == .failing }

    /// `status`: what the relay said last, and when. `sent`: what it took last.
    static func of(choice: Bool?, status: RelayStatus?, at: Date?, sent: PushSent?, token: String?, env: String, topic: String) -> BannerState {
        if let push = status?.push, !push.direct(to: topic) { return .notPossible }
        guard let choice else { return .notAsked }
        guard choice else { return .off }
        guard let token, let sent, sent.token == token, sent.env == env else { return .noAddress }
        // What the relay said before the last send is old.
        guard let push = status?.push, let at, at > sent.at else { return .on }
        switch push.state {
        case "no_address": return .noAddress
        case "failing": return .failing
        default: return .on
        }
    }
}

/// What the app can offer after a pairing.
public enum BannerOffer: Equatable, Sendable {
    /// The relay sends them itself, through Apple.
    case direct
    case notPossible
    /// An older relay, which does not seal its pushes. They work, and Apple can read the relay's name.
    case olderRelay

    static func of(_ push: RelayStatus.Push?, topic: String) -> BannerOffer {
        guard let push else { return .olderRelay }
        return push.direct(to: topic) ? .direct : .notPossible
    }
}
