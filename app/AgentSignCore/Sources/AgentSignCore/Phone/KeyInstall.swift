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

    /// What does not work before the owner installs the `open` keys. With another login key in place, logins
    /// go on. Git signs with the first git key only.
    static func untilThen(_ open: [PhoneKey], installed: [PhoneKey]) -> String {
        func isLogin(_ k: PhoneKey) -> Bool { k.kind != .git && k.kind != .sshCA }
        if open.contains(where: isLogin), !installed.contains(where: isLogin) { return "Until then, logins fail." }
        if open.contains(where: { $0.raw == "git" }) { return "Until then, GitHub shows your commits as Unverified." }
        return open.count == 1 ? "Until then, it does not work." : "Until then, they do not work."
    }

    /// `line`: the public key, as `ssh` writes it. `relay`: the name of a paired relay.
    public init(_ key: PhoneKey, line: String, relay: String?, isDone: Bool = false) {
        self.key = key
        self.isDone = isDone
        switch key.kind {
        case .git?:
            place = "On GitHub"
            why = "Until this is done, GitHub shows the commits that you sign with this key as Unverified."
            steps = [
                HelpStep("Open GitHub on your computer", "Go to Settings, SSH and GPG keys, New SSH key."),
                HelpStep("Set Key type to Signing Key"),
                HelpStep("Paste this key and save it", nil, .init(line)),
            ]
            share = line
            shareTitle = "Send the key to your computer"
            gitHub = URL(string: "https://github.com/settings/ssh/new")
        case .sshCA?:
            var page = ServerSetup(relay: relay, accessKey: line).page(.access)
            // The helper asks for the key `ssh-ca`, unless this file names another.
            if key.raw != "ssh-ca", let i = page.steps.firstIndex(where: { $0.commands.contains { $0.line.contains("vm/agent-sign-unlock") } }) {
                page.steps[i].commands.append(.init("echo CA_KEY=\(key.raw) >> /etc/agent-sign/unlock.conf", "Use this key:"))
            }
            place = "Only for access without asking each time"
            why = "\(relay ?? "Your server") can then log in to another server for a time that you pick. Normal logins do not need this key."
            steps = page.steps
            share = page.script
            shareTitle = "Send these steps to your computer"
        case .login?, nil:
            place = "On each server that your agent logs in to"
            why = "Until this is done, logins with this key fail."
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
    var next: KeyInstall? { open.first }

    /// The line over the list of the last setup screen. Nil: no key is left.
    var left: String? {
        guard !open.isEmpty else { return nil }
        return "Now install your new \(open.count == 1 ? "key" : "keys"). " + KeyInstall.untilThen(open.map(\.key), installed: filter(\.isDone).map(\.key))
    }

    private var open: [KeyInstall] { filter { !$0.isDone && !$0.isOptional } }
}
