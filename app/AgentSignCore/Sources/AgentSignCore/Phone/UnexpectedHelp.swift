import Foundation

/// One step that the owner does by hand, with the commands for it.
public struct HelpStep: Equatable, Identifiable {
    public struct Command: Equatable, Identifiable {
        /// What the command does. Nil: the step says it.
        public var lead: String?
        public var line: String
        public var id: String { line }

        public init(_ line: String, _ lead: String? = nil) {
            self.lead = lead
            self.line = line
        }
    }

    /// One part of the command that the owner replaces, and what it is.
    public struct Value: Equatable, Identifiable {
        public var example: String
        public var meaning: String
        public var id: String { example }
    }

    public var title: String
    public var text: String?
    public var commands: [Command]
    public var values: [Value]
    public var id: String { title }

    public init(_ title: String, _ text: String? = nil, _ commands: Command..., values: KeyValuePairs<String, String> = [:]) {
        self.title = title
        self.text = text
        self.commands = commands
        self.values = values.map { Value(example: $0.key, meaning: $0.value) }
    }
}

/// `Did not expect this?`: what happened, and what to do now, the most urgent step first.
public struct UnexpectedHelp: Equatable {
    public static let title = "You did not expect this request"

    public let first: String
    public let steps: [HelpStep]
    public let claims: [ClaimRow]
    public let relay: String
    public let rk: String
    public let removeFooter: String

    private enum Outcome { case nothing, signed }

    /// `relay`, `rk`: for a request that is not in the history yet. Then nobody knows how it ends.
    public init(_ r: HistoryEntry.Request?, relay name: String, rk: String, words: DeviceWords = .iPhone) {
        let kind = r?.kind ?? .unknown
        relay = name
        self.rk = rk
        claims = r?.claims ?? []
        removeFooter = "Your other devices still get its requests."
        let outcome: Outcome
        switch r?.result {
        case .denied?: (outcome, first) = (.nothing, "You denied it, so nothing was signed.")
        case .deniedOn(let d)?:
            (outcome, first) = (.nothing, "It was denied on \(CardText.device(d)), so nothing was signed.")
        case .refused?: (outcome, first) = (.nothing, "Agent Sign refused it, so nothing was signed.")
        case .expired?: (outcome, first) = (.nothing, "Nobody answered, so nothing was signed.")
        case .notConfirmed?: (outcome, first) = (.signed, "The signature may have been used. Act as if it was.")
        case .approved?, .approvedOn?:
            (outcome, first) = (.signed, kind == .access ? "It was approved, so \(name) got SSH access. Agent Sign cannot cancel it. Act now, in this order."
                : "It was approved, so a signature was sent. Act now.")
        case .notKnown?, .leftTo?: (outcome, first) = (.signed, "This \(words.name) does not know how it ended. Act as if it was approved.")
        case .ended?, .failed?, .noTouch?, .noAnswer?, .noYubiKey?, .noMorePINs?, .notFetched?:
            (outcome, first) = (.nothing, "This \(words.name) sent no signature.")
        case nil: (outcome, first) = (.nothing, "Deny it if it still waits.")
        }

        let find = HelpStep("On \(name), find the program", "Compare the running programs with the reported details.", .init(Self.whoAsked))
        let stop = HelpStep("On \(name), stop the agent")
        guard outcome == .signed else {
            steps = [find, stop]
            return
        }
        switch kind {
        case .access:
            steps = [
                HelpStep("On each server, remove the key", "Delete the cert-authority line of the SSH access key. New logins stop at once, for every relay that uses this key.",
                         .init(Self.findKeyLine, "Show the files that have the line:")),
                HelpStep("On each server, end the open sessions", "Removing the key does not close them.",
                         .init(Self.sessions, "Show the open sessions:"), .init(Self.endSession, "End each session. Its number stands after pid= in the list:")),
                stop,
            ]
        case .login:
            // Only a name that the owner gave to the host key.
            let host = r?.checked.first { $0.label == "Host" }?.value.whole
            steps = [HelpStep("On \(host ?? "the server"), end the session", nil,
                              .init(Self.sessions, "Show the open sessions:"), .init(Self.endSession, "End each session. Its number stands after pid= in the list:")), find, stop]
        case .commit, .tag: steps = [HelpStep("Do not merge or push it"), find, stop]
        case .unknown: steps = [find, stop]
        }
    }

    /// The log of the relay names the account and the program of each request.
    static let whoAsked = "sudo journalctl -u agent-sign -n 50"
    /// Also in the file of a user that has no authorized_keys of its own.
    static let findKeyLine = "sudo grep -rns cert-authority /root/.ssh /home/*/.ssh /etc/ssh"
    static let sessions = "sudo ss -tnp state established '( sport = :22 )'"
    static let endSession = "sudo kill <pid>"
}

/// The relay's requests of today, for the link under the steps.
public struct RequestsToday: Equatable {
    public var today: Int
    public var approved: Int
    public var text: String { "\(today) today, \(approved) approved" }

    public init(_ entries: [HistoryEntry], rk: String, now: Date, calendar: Calendar = .current) {
        let mine = entries.filter { $0.request?.rk == rk && calendar.isDate($0.date, inSameDayAs: now) }
        today = mine.count
        approved = mine.filter {
            switch $0.request?.result {
            case .approved?, .approvedOn?: return true
            default: return false
            }
        }.count
    }
}
