import Foundation

/// `Set up a server`: short pages with the commands of the guides (docs/operations.md, relay/README.md,
/// contrib/README.md). A test finds each command there, so the two cannot drift apart.
public struct ServerSetup {
    public enum Topic: String, CaseIterable, Hashable, Identifiable, Sendable {
        /// The keys have pages of their own (`KeyInstall`). `access` is the one of the SSH access key.
        case relay, agent, access
        public var id: String { rawValue }
    }

    public struct Page: Identifiable {
        public var topic: Topic
        public var title: String
        /// What it is for, in the list of the pages.
        public var use: String
        public var steps: [HelpStep]
        /// The whole guide, with the other ways.
        public var guide: URL?
        public var id: Topic { topic }
        /// All steps as one text for the computer.
        public var script: String { HelpStep.script(steps) }
    }

    public let pages: [Page]
    public func page(_ t: Topic) -> Page { pages.first { $0.topic == t }! }

    /// `relay`: the name of a paired relay. `accessKey`: the public key line of the SSH access key. Nil: the
    /// examples of the guides. `words`: the device that shows it.
    public init(relay: String? = nil, accessKey: String? = nil, words w: DeviceWords = .iPhone) {
        let user = "the user that your agent runs as"
        pages = [
            Page(topic: .relay, title: "Install the relay", use: "The program on your server that sends requests", steps: [
                HelpStep("On your server, get the tools", "On Debian 13, Ubuntu 24.04, or newer. An older system needs Go from go.dev/dl in place of golang-go.",
                         .init("sudo apt install git golang-go openssh-client curl qrencode")),
                HelpStep("Build the relay", "On an ARM server, put GOARCH=arm64 in front of the last command.",
                         .init("git clone https://github.com/evanmroche/agent-sign.git"), .init("cd agent-sign"), .init("relay/deploy/build.sh")),
                HelpStep("Give it an https address", "This \(w.name) calls the relay there. With Tailscale on both, this command prints one:",
                         .init("sudo tailscale serve --bg --https=443 http://127.0.0.1:7443")),
                HelpStep("Install it", nil, .init("cd relay/dist/agent-sign-*"),
                         .init("sudo ./install.sh build-vm https://signer.example.com 127.0.0.1 agent", "With your own values:"),
                         values: ["build-vm": "a name for the relay", "https://signer.example.com": "the address of step 3", "agent": user]),
                HelpStep("Check it, then pair", nil, .init("sudo agent-sign health", "This prints ok:"),
                         .init("sudo agent-sign pair", w.isMac ? "Then paste the link that this shows:" : "Then scan the code that this shows:")),
            ], guide: URL(string: "https://github.com/evanmroche/agent-sign/blob/main/relay/README.md#install-on-a-linux-server")),
            Page(topic: .agent, title: "Connect your agent", use: "So that its requests come here", steps: [
                HelpStep("On your server, become the user of your agent", "Do this also when you are logged in as that user: only a new login may use the relay.",
                         .init("sudo -iu agent"), values: ["agent": user]),
                HelpStep("Connect it to the relay", nil, .init("echo 'export SSH_AUTH_SOCK=/run/agent-sign/agent.sock' >> ~/.profile"), .init(". ~/.profile")),
                HelpStep("Turn on git signing", nil, .init("agent-sign-git-setup")),
                HelpStep("Try it", "The request comes to this \(w.name).", .init(Self.test)),
                HelpStep("Restart your agent", "It then uses the relay too."),
            ], guide: URL(string: "https://github.com/evanmroche/agent-sign/blob/main/docs/operations.md#first-install")),
            Page(topic: .access, title: "SSH access", use: "Let an agent log in for a time that you pick", steps: [
                HelpStep("Find the address of the relay", "Run this there. Take the first address.", .init("hostname -I")),
                HelpStep("On the other server, trust the key", "Add this line to ~/.ssh/authorized_keys of the user that the agent logs in as.",
                         .init(Self.trustLine(relay: relay, key: accessKey)), values: ["10.0.0.30": "the address of step 1"]),
                HelpStep("On the relay, install the helper", "As root, in the folder contrib of the source. Then set HostName in 50-agent-sign.conf to the other server.",
                         .init("install -m 0755 vm/agent-sign-unlock vm/agent-sign-lock /usr/local/bin/"),
                         .init("install -m 0644 vm/50-agent-sign.conf /etc/ssh/ssh_config.d/"),
                         .init("ssh-keyscan -t ed25519 10.0.0.1 > /etc/ssh/agent-sign_known_hosts"),
                         .init("loginctl enable-linger agent"),
                         values: ["10.0.0.1": "the address of the other server", "agent": user]),
                HelpStep("On the other server, limit open sessions", "The time that you pick stops only new logins. The full guide has the steps, under On the server."),
                HelpStep("Try it", "As the user of the agent. Approve on this \(w.name), then log in.", .init("agent-sign-unlock"), .init("ssh server")),
            ], guide: URL(string: "https://github.com/evanmroche/agent-sign/blob/main/contrib/README.md")),
        ]
    }

    /// A commit in a new folder, with a name of its own. So it works on a server where git is not set up yet.
    static let test = "cd \"$(mktemp -d)\" && git init -q && git -c user.name=Test -c user.email=test@example.com commit --allow-empty -S -m \"Test\""

    /// The line that lets a server accept the certificates of a relay. Its address is an example.
    static func trustLine(relay: String?, key: String?) -> String {
        "cert-authority,principals=\"agent-sign-\(relay ?? "build-vm")\",from=\"10.0.0.30\",no-agent-forwarding,no-port-forwarding,no-X11-forwarding "
            + (key ?? "ecdsa-sha2-nistp256 AAAA... iphone-agent-sign-ca")
    }
}

extension HelpStep {
    /// The steps as text that a shell can read: all words are comments.
    static func script(_ steps: [HelpStep]) -> String {
        steps.enumerated().map { i, s in
            var lines = ["# \(i + 1). \(s.title)"]
            if let t = s.text { lines.append("# \(t)") }
            for c in s.commands { lines += (c.lead.map { ["# \($0)"] } ?? []) + [c.line] }
            lines += s.values.map { "# \($0.example): \($0.meaning)" }
            return lines.joined(separator: "\n")
        }.joined(separator: "\n\n") + "\n"
    }
}
