import Foundation

/// `Set up a server`: three short pages with the commands of the guides (README.md, relay/README.md,
/// contrib/README.md). A test finds each command there, so the two cannot drift apart.
public struct ServerSetup {
    public struct Page: Identifiable {
        public var title: String
        public var text: String
        public var steps: [HelpStep]
        public var id: String { title }
    }

    public let pages: [Page]

    /// `relay`: the name of a paired relay, for the certificate. `accessKey`: the public key line of the
    /// SSH access key. Nil: the guides' own examples.
    public init(relay: String? = nil, accessKey: String? = nil) {
        let name = relay ?? "build-vm", key = accessKey ?? "ecdsa-sha2-nistp256 AAAA... iphone-agent-sign-ca"
        pages = [
            Page(title: "Install the relay", text: "The relay is the program on your server that sends requests. Put your own names and addresses into the commands.", steps: [
                HelpStep("Build it", "On a computer with the source of Agent Sign. For an ARM server, set GOARCH=arm64.", .init("relay/deploy/build.sh")),
                HelpStep("Copy it to the server", nil, .init("scp -r relay/dist/agent-sign-*-linux-amd64 build-vm:")),
                HelpStep("On the server, install it", "In the copied folder. It wants a name, the https address, the IP address of the proxy, and the user of the agent.",
                         .init("sudo ./install.sh build-vm https://signer.example.com 10.0.0.2 agent")),
                HelpStep("Check it", "It prints ok.", .init("sudo agent-sign health")),
            ]),
            Page(title: "Pair it, then sign", text: "Log in again as the user of the agent first, so that the new group counts.", steps: [
                HelpStep("On the server, make a link", "Scan the code with this iPhone.", .init("sudo agent-sign pair")),
                HelpStep("Connect the agent", "As the user of the agent. The second command lists your keys.",
                         .init("export SSH_AUTH_SOCK=/run/agent-sign/agent.sock"), .init("ssh-add -l")),
                HelpStep("Sign a test commit", "In a repo that you do not need.", .init("agent-sign-git-setup"), .init("git commit --allow-empty -S -m \"Test\"")),
            ]),
            Page(title: "SSH access for a time", text: "An agent can then log in to a server for the time that you pick. Run these commands as root, in the folder contrib of the source.", steps: [
                HelpStep("On the server, trust the key", "Add this line to ~/.ssh/authorized_keys of the user that the agent logs in as. Put the IP address of the relay after from.",
                         .init("cert-authority,principals=\"agent-sign-\(name)\",from=\"10.0.0.30\",no-agent-forwarding,no-port-forwarding,no-X11-forwarding \(key)")),
                HelpStep("On the server, end old sessions", "A certificate stops only new logins. This program also ends the open sessions. Put the SSH access key into ssh-ca.pub first, and set SRC and RELAY_NAME in session-cap.conf.",
                         .init("install -d -m 0755 /etc/agent-sign"), .init("ssh-keygen -lf ssh-ca.pub | awk '{print $2}' > /etc/agent-sign/ca.fp"),
                         .init("install -m 0755 host/agent-sign-session-cap /usr/local/sbin/"),
                         .init("install -m 0644 host/session-cap.conf.example /etc/agent-sign/session-cap.conf"),
                         .init("install -m 0644 host/agent-sign-session-cap.service host/agent-sign-session-cap.timer /etc/systemd/system/"),
                         .init("systemctl daemon-reload && systemctl enable --now agent-sign-session-cap.timer"),
                         .init("agent-sign-session-cap --dry-run", "Check it:")),
                HelpStep("On the relay, install the helper", "Set HostName in 50-agent-sign.conf to the server.",
                         .init("install -m 0755 vm/agent-sign-unlock vm/agent-sign-lock /usr/local/bin/"),
                         .init("install -m 0644 vm/50-agent-sign.conf /etc/ssh/ssh_config.d/"),
                         .init("ssh-keyscan -t ed25519 10.0.0.1 > /etc/ssh/agent-sign_known_hosts"),
                         .init("ssh-keygen -lf /etc/ssh/agent-sign_known_hosts", "Compare this with the key on the server itself:"),
                         .init("loginctl enable-linger agent")),
                HelpStep("Ask for access", "As the user of the agent. Approve on this iPhone, then log in.", .init("agent-sign-unlock"), .init("ssh server")),
            ]),
        ]
    }
}
