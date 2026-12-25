import Foundation

/// How the owner puts one public key where it is used. Until that is done, the key signs, and nobody
/// accepts it.
public struct KeyInstall: Equatable, Identifiable {
    public var key: PhoneKey
    /// The owner said so. The app cannot look.
    public var isDone: Bool
    /// Where the key goes, for a list.
    public var place: String
    /// What does not work until then.
    public var why: String
    public var steps: [HelpStep]
    /// What goes to the computer: the command, or the key alone.
    public var share: String
    public var shareTitle: String
    /// The page with the settings of GitHub, for the first step.
    public var gitHub: URL?
    public var id: String { key.raw }

    /// The access key helps only an owner who wants it.
    public var isOptional: Bool { key.kind == .sshCA }

    /// `line`: the public key, as `ssh` writes it. `relay`: the name of a paired relay.
    public init(_ key: PhoneKey, line: String, relay: String?, isDone: Bool = false) {
        self.key = key
        self.isDone = isDone
        switch key.kind {
        case .git?:
            place = "On GitHub"
            why = "Until this is done, GitHub shows the commits that you approve as Unverified."
            steps = [
                HelpStep("Open GitHub on your computer", "Go to Settings, SSH and GPG keys, New SSH key."),
                HelpStep("Set Key type to Signing Key"),
                HelpStep("Paste this key and save it", nil, .init(line)),
                HelpStep("On your server, turn on signing", "As the user of your agent.", .init("agent-sign-git-setup")),
            ]
            share = line
            shareTitle = "Send the key to your computer"
            gitHub = URL(string: "https://github.com/settings/ssh/new")
        case .sshCA?:
            let from = relay ?? "your server"
            let trust = ServerSetup(relay: relay, accessKey: line).pages[2].steps[0].commands[0].line
            place = "Only for access without asking each time"
            why = "\(from) can then log in to another server for a time that you pick. Normal logins do not need this key."
            steps = [
                HelpStep("Find the address of \(from)", "Run this on \(from). Take the first address.", .init("hostname -I")),
                HelpStep("Log in to the other server", "Use the account that your agent logs in with."),
                HelpStep("Add this line to ~/.ssh/authorized_keys", "Put the address of step 1 in place of 10.0.0.30.", .init(trust)),
            ]
            share = trust
            shareTitle = "Send the line to your computer"
        case .login?, nil:
            place = "On each server that your agent logs in to"
            why = "Until this is done, the logins that you approve fail."
            // The new line in front: the file may end in the middle of a line.
            let add = "mkdir -p ~/.ssh && printf '\\n%s\\n' '\(line)' >> ~/.ssh/authorized_keys && chmod 700 ~/.ssh && chmod 600 ~/.ssh/authorized_keys"
            steps = [
                HelpStep("Log in to the server from your computer", "Use the account that your agent logs in with."),
                HelpStep("Run this command there", nil, .init(add)),
                HelpStep("Do the same on each other server"),
            ]
            share = add
            shareTitle = "Send the command to your computer"
        }
    }
}

public extension [KeyInstall] {
    /// The main button of the last setup screen: the first key that is not installed. The optional one
    /// never is.
    var next: KeyInstall? { first { !$0.isDone && !$0.isOptional } }
}
