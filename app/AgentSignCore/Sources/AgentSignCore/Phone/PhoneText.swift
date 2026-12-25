import Foundation

/// Texts of the iPhone app that no other type holds.
public enum PhoneText {
    /// "a", "a and b", "a, b and c".
    static func list(_ names: [String]) -> String {
        guard names.count > 1, let last = names.last else { return names.first ?? "" }
        return "\(names.dropLast().joined(separator: ", ")) and \(last)"
    }

    /// The text with a full stop.
    static func sentence(_ s: String) -> String { s.hasSuffix(".") ? s : s + "." }

    /// After a tap on the banner of a relay that is not paired.
    public static let notPaired = Words(.notice, CardText.Banner.unpairedTap)
    /// The relays know only the connection key from before.
    public static let pairAgain = Words(.notice, "Pair each relay again", "This iPhone has a new connection key.")

    public static let keyIsGone = Words(.plain, "This key is gone")
    /// The owner made the missing keys.
    public static let newKeys = Words(.ok, "New keys made", "Install them on your servers and GitHub. Until then, logins fail.")

    /// Why a pasted or opened link is no good. `error`: from `PairingLink`.
    public static func badLink(_ error: Error) -> Words {
        switch "\(error)" {
        case "not an Agent Sign pairing link": return Words(.danger, "This is not an Agent Sign pairing link.", "It starts with agentsign://pair.")
        case "unsupported pairing link version": return Words(.notice, "This link needs a newer Agent Sign.", "Update the app.")
        default: return Words(.danger, "The link is not complete.", "Copy all of it.")
        }
    }

    public static let whyBanners = "A request waits for 60 seconds only. A banner tells you at once."

    /// Under the title of the question about banners.
    public static func bannerOffer(_ o: BannerOffer, relay: String) -> Words {
        switch o {
        case .direct: return Words(.plain, "Banners from \(relay)", whyBanners)
        case .olderRelay:
            return Words(.notice, "Banners from \(relay)",
                         "\(whyBanners) Until you update \(relay), Apple can read its name and the ID of each request.")
        case .notPossible:
            return Words(.gray, "\(relay) cannot send banners", "Keep this app open while your agent works.")
        }
    }
}
