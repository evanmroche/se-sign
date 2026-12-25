#if os(macOS)
import CryptoKit
import Foundation

/// The real approval card with an invented commit, for an owner who wants to see it before the first
/// real one. No relay and no key is behind it, so it signs nothing, and its end says so.
public enum DeskSampleRequest {
    @MainActor private static var open: PanelApprover?

    static let relay = Relay(name: "Sample", url: URL(string: "https://sample.example.com")!, key: Data(repeating: 1, count: 32).base64URL)

    private static let change = SampleChange(old: ["Sources/PodTimer.swift": .file(1), "README.md": .file(1)],
                                             new: ["Sources/PodTimer.swift": .file(2), "README.md": .file(1), "Tests/PodTimerTests.swift": .file(3)])

    /// It goes through the same checks as a real one, so a new person sees what a card tells. It holds the
    /// public key "sample", which is no key, so nothing could sign it.
    static func make(now: Date = Date()) -> (request: SignRequest, review: Review) {
        let who = "Ada Lovelace <ada@example.com> \(Int(now.timeIntervalSince1970)) +0000"
        let commit = Data("tree \(change.tree)\nparent \(change.parent ?? "")\nauthor \(who)\ncommitter \(who)\n\nSample request, it signs nothing\n".utf8)
        var w = SSHWriter()
        w.string("git")
        w.string("")
        w.string("sha512")
        w.string(Data(SHA512.hash(data: commit)))
        let start = Int(now.timeIntervalSince1970), key = Data("sample".utf8)
        var r = SignRequest(id: Data(repeating: 0, count: 16).base64URL, relay: relay.name, rk: relay.rk, state: "pending", created: start, expires: start + 60,
                            key: "yk-git", publicKey: key.base64EncodedString(), data: (Data("SSHSIG".utf8) + w.data).base64EncodedString())
        r.payload = commit.base64EncodedString()
        r.objects = change.objects
        r.remote = "https://github.com/example/widgets"
        r.caller = .init(user: "ada", cmdline: "git commit -S", cwd: "/home/ada/widgets", chain: ["agent-sign-git", "git", "bash", "claude", "zsh"])
        let v = Checks.content(r, relay: relay, context: CheckContext(keyBlobs: ["yk-git": key], hostPins: [:]))
        return (r, v)
    }

    /// Nothing while another one is open.
    @MainActor
    public static func show(_ onAnswer: @escaping @Sendable (DeskAnswer) -> Void = { _ in }) {
        guard open == nil else { return }
        let approver = PanelApprover()
        open = approver
        Thread.detachNewThread {
            let (request, review) = make()
            var card = DeskCard(request: request, review: review, relay: relay.name, phase: .notReady, deadline: Date().addingTimeInterval(60))
            let answer = approver.ask(card)
            card.phase = .ended(.sample)
            approver.show(card) { _ in }
            Task { @MainActor in if open === approver { open = nil } }
            onAnswer(answer)
        }
    }

    /// For a real request.
    @MainActor
    public static func close() { open?.close() }
}
#endif
