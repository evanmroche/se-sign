import Foundation

/// Why a pairing did not work, for the owner: what happened, a command for the relay's machine, and
/// the one next step.
public struct PairProblem: Equatable {
    public enum Step: Equatable, Sendable {
        /// The form stays, and its button tries again.
        case tryAgain
        /// This link is of no more use.
        case close
        /// The page of the other relay with this name, by its rk.
        case showRelay(String)
    }

    /// The red text, and a command.
    public var words: Words
    public var step: Step
    public var button: String
    /// iOS blocks the way to the relay, and its settings can change that.
    public var canOpenSettings = false
    /// The relay can have paired another device with this link.
    public var mayHaveArrived = true

    init(_ step: Step, _ button: String, _ fact: String, command: String? = nil) {
        self.step = step
        self.button = button
        words = Words(.danger, fact, command: command)
    }

    /// `device`: the name that this device sent.
    public init(_ error: PairError, relay: String, device: String, _ w: DeviceWords) {
        let pair = "Pair", again = "Try again", close = "Close", command = "sudo agent-sign pair"
        let offline = "Cannot reach \(relay). Is Tailscale or the VPN on?"
        switch error.trouble {
        case .deviceTaken:
            self.init(.tryAgain, pair, "\(relay) already has a device named \(ShownText.oneLine(device)). Type another name, or remove the old one on \(relay):",
                      command: DeviceName.unpairCommand(device))
        case .badDeviceName:
            self.init(.tryAgain, pair, DeviceName.refusal)
            mayHaveArrived = false
        case .nameTaken(let other, let rk):
            self.init(.showRelay(rk), "Show it", "You already paired another relay named \(other). Remove that one first if this one replaces it.")
            mayHaveArrived = false
        case .oldLink:
            self.init(.close, close, "This link was used already, or is older than 10 minutes. Run this again and \(w.isMac ? "paste the new link" : "scan the new code"):",
                      command: command)
        case .wrongRelay:
            self.init(.close, close, "The answer is not from \(relay). Do not pair. Run this again on the server:", command: command)
        case .notConfirmed:
            let words = CardText.pairingNotConfirmed(relay: relay, w)
            self.init(.close, close, "\(words.fact). \(words.sentence ?? "")", command: words.command)
            mayHaveArrived = false  // the command removes every device
        case .full:
            let look = CardText.beforePairingAgain.command
            self.init(.close, close, "\(relay) has 4 devices already. To see them and remove one, run this on \(relay):", command: look)
            mayHaveArrived = false  // the same command
        case .keyHeld:
            self.init(.close, close, "Another device on \(relay) already has this key. Remove it there first.")
        case .cannotSave:
            self.init(.tryAgain, again, "\(relay) could not save the pairing. Check its disk.")
        case .noKeys:
            self.init(.tryAgain, again, PhoneText.sentence(error.description))
            mayHaveArrived = false
        case .badLink:
            self.init(.close, close, "The link is not complete. Copy all of it.")
            mayHaveArrived = false
        case .notReached:
            self.init(.tryAgain, again, offline)
        case .relay(let t):
            switch t {
            case .noAnswer: self.init(.tryAgain, again, offline)
            case .relayIsNewer, .relayIsOlder: self.init(.close, close, CardText.trouble(t, relay: relay, w).fact)
            default: self.init(.tryAgain, again, CardText.trouble(t, relay: relay, w).fact)
            }
            canOpenSettings = !w.isMac && (t == .localNetworkBlocked || t == .maybeLocalNetwork)
        case .other(let why):
            self.init(.tryAgain, again, PhoneText.sentence("The pairing did not work. \(CutText(ShownText.oneLine(why)).shown)"))
        }
    }

    /// What a new pairing does, under the form.
    public static func note(relay: String, _ w: DeviceWords) -> String {
        "\(relay) gets the public keys of this \(w.name). It can then ask for signatures. "
            + (w.isMac ? "Each one needs \(w.bio) or your YubiKey." : "Each one needs your \(w.bio). You choose banners in the next step.")
    }

    /// The address of a link as the owner reads it: https is always there, so it says nothing.
    public static func address(_ url: URL) -> String {
        let s = url.absoluteString
        let short = s.hasPrefix("https://") ? String(s.dropFirst("https://".count)) : s
        return short.hasSuffix("/") ? String(short.dropLast()) : short
    }
}

/// What the camera read in a code.
public enum Scanned: Equatable {
    case link(PairingLink)
    /// Not for us. The camera goes on.
    case no(String)

    public init(_ text: String) {
        do { self = .link(try PairingLink(text)) } catch {
            let why = PhoneText.badLink(error)
            self = .no(why.tone == .notice ? [why.fact, why.sentence].compactMap { $0 }.joined(separator: " ") : "This is not an Agent Sign pairing code.")
        }
    }
}
