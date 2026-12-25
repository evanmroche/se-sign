import Foundation

/// `Set up a server`: three short pages with the commands of the guides (README.md, relay/README.md,
/// contrib/README.md). A test finds each command there, so the two cannot drift apart.
public struct ServerSetup {
    public enum Topic: String, CaseIterable, Hashable, Identifiable, Sendable {
        case relay, keys, access
        public var id: String { rawValue }
        public var next: Topic? { Self.allCases.firstIndex(of: self).flatMap { $0 + 1 < Self.allCases.count ? Self.allCases[$0 + 1] : nil } }
    }

    public struct Page: Identifiable {
        public var topic: Topic
        public var title: String
        /// What it is for, in the list of the pages.
        public var use: String
        public var steps: [HelpStep]
        public var id: Topic { topic }
    }

    public let pages: [Page]
    public func page(_ t: Topic) -> Page { pages.first { $0.topic == t }! }

    /// `relay`: the name of a paired relay, for the certificate. `keys`: the public key lines, by kind.
    /// `source`: where the source of Agent Sign is. Without them, the pages show the examples of the guides.
    public init(relay: String? = nil, keys: [KeyKind: String] = [:], source: URL? = nil) {
        let name = relay ?? "build-vm"
        func key(_ k: KeyKind, _ comment: String) -> String { keys[k] ?? "ecdsa-sha2-nistp256 AAAA... iphone-agent-sign-\(comment)" }
        let build = source.map { [HelpStep.Command("git clone \($0.absoluteString)", "Get the source:"), .init("relay/deploy/build.sh", "Then, in its folder:")] }
            ?? [.init("relay/deploy/build.sh")]
        var first = HelpStep("Build it", "On a computer with Go, in the folder of the Agent Sign source.")
        first.commands = build
        pages = [
            Page(topic: .relay, title: "Install the relay", use: "The program on your server that sends requests", steps: [
                first,
                HelpStep("Copy it to the server", nil, .init("scp -r relay/dist/agent-sign-*-linux-amd64 build-vm:")),
                HelpStep("On the server, install it", "In the copied folder. Put your own values into the command.",
                         .init("sudo ./install.sh build-vm https://signer.example.com 10.0.0.2 agent"),
                         values: ["build-vm": "a name for the relay", "https://signer.example.com": "its address, which this iPhone can reach",
                                  "10.0.0.2": "the IP address of your reverse proxy", "agent": "the user that the agent runs as"]),
                HelpStep("Check it, then pair", nil, .init("sudo agent-sign health", "This prints ok:"), .init("sudo agent-sign pair", "Then scan the code that this shows:")),
            ]),
            Page(topic: .keys, title: "Login key and git key", use: "Log in to servers, sign commits", steps: [
                HelpStep("On each server, add the login key", "Add this line to ~/.ssh/authorized_keys of the user that you log in as.", .init(key(.login, "login"))),
                HelpStep("On GitHub, add the git key", "In Settings, SSH and GPG keys, as a signing key.", .init(key(.git, "git"))),
                HelpStep("On the relay, connect the agent", "Log in again as the user of the agent first.",
                         .init("export SSH_AUTH_SOCK=/run/agent-sign/agent.sock"), .init("agent-sign-git-setup")),
                HelpStep("Try it", "In a repo that you do not need. The request comes to this iPhone.", .init("git commit --allow-empty -S -m \"Test\"")),
            ]),
            Page(topic: .access, title: "SSH access", use: "Let an agent log in for a time that you pick", steps: [
                HelpStep("On the server, trust the access key", "Add this line to ~/.ssh/authorized_keys of the user that the agent logs in as.",
                         .init("cert-authority,principals=\"agent-sign-\(name)\",from=\"10.0.0.30\",no-agent-forwarding,no-port-forwarding,no-X11-forwarding \(key(.sshCA, "ca"))"),
                         values: ["10.0.0.30": "the IP address of the relay"]),
                HelpStep("On the relay, install the helper", "As root, in the folder contrib of the source. Then set HostName in 50-agent-sign.conf to the server.",
                         .init("install -m 0755 vm/agent-sign-unlock vm/agent-sign-lock /usr/local/bin/"),
                         .init("install -m 0644 vm/50-agent-sign.conf /etc/ssh/ssh_config.d/"),
                         .init("ssh-keyscan -t ed25519 10.0.0.1 > /etc/ssh/agent-sign_known_hosts"),
                         .init("loginctl enable-linger agent"),
                         values: ["10.0.0.1": "the IP address of the server", "agent": "the user that the agent runs as"]),
                HelpStep("On the server, limit open sessions", "The time that you pick stops only new logins. The program in contrib/host ends open sessions too. Its steps are in contrib/README.md, under On the server."),
                HelpStep("Try it", "As the user of the agent. Approve on this iPhone, then log in.", .init("agent-sign-unlock"), .init("ssh server")),
            ]),
        ]
    }
}
