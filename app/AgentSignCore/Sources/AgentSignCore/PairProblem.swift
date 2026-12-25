import Foundation

/// Why a pairing did not work, for the owner: what happened, a command for the relay's machine, and
/// the one next step.
public struct PairProblem: Equatable {
    public enum Step: Equatable, Sendable {
        /// The form stays, and its button tries again.
        case tryAgain
        /// This link is of no more use.
        case close
        /// A new code from the relay goes on.
        case scan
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
    /// A danger, not only a mistake: something may stand between this device and the relay. It gets a red block.
    public var alarm: Words?
    /// How to start again, apart from the way out. Its command makes a new code.
    public var restart: Words?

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
            self.init(w.isMac ? .close : .scan, w.isMac ? close : Self.scanTitle,
                      "This link was used already, or is older than 10 minutes. Run this on your server for a new \(w.isMac ? "link" : "code"):", command: command)
        case .wrongRelay:
            self.init(.close, close, "")
            alarm = Words(.danger, "Another computer answered, not \(relay)",
                          "Nothing was paired. Is the address above the one of your server?")
            restart = Words(.plain, "Start again on the server", "Only if the address is right, for a new \(w.isMac ? "link" : "code"):", command: command)
        case .notConfirmed:
            self.init(.close, close, "")
            alarm = CardText.pairingNotConfirmed(relay: relay, w)
            mayHaveArrived = false  // the command removes every device
        case .full:
            self.init(.close, close, "\(relay) has 4 devices already. To see them and remove one, run this on \(relay):", command: Self.look)
            mayHaveArrived = false  // the same command
        case .keyHeld:
            self.init(.close, close, "Another device on \(relay) already has this key. To see it and remove it, run this on \(relay):", command: Self.look)
            mayHaveArrived = false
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

    public static let scanTitle = "Scan the code"
    private static let look = CardText.beforePairingAgain.command

    /// What a new pairing does, under the form.
    public static func note(relay: String) -> String {
        "\(relay) can then ask you. Nothing is signed without your yes."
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
