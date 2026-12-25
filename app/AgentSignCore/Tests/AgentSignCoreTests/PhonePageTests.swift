import XCTest
@testable import AgentSignCore

/// The pages of the history, the help and the server setup.
final class PhonePageTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let utc = TimeZone(identifier: "UTC")!
    private static let time = ListTime(now: now, locale: Locale(identifier: "en_GB"), timeZone: utc)
    private static let all: [HistoryEntry.Result] = [
        .approved, .denied, .expired, .refused, .notConfirmed, .notKnown, .failed, .ended, .approvedOn("mac-desk"), .deniedOn("mac-desk"),
        .noTouch, .noAnswer, .noYubiKey, .noMorePINs, .notFetched, .leftTo("mac-desk"),
    ]

    private static let kinds: [RequestKind] = [.login, .commit, .tag, .access, .unknown]

    private static func entry(_ result: HistoryEntry.Result, _ kind: RequestKind = .login, rk: String = "rk1", ago: TimeInterval = 0,
                              checked: [CheckedRow] = [CheckedRow("User", "root")]) -> HistoryEntry {
        HistoryEntry(date: now - ago, .request(.init(
            id: "r", act: "An act", kind: kind, level: .routine, result: result, reason: nil, relay: "build-vm", rk: rk, device: "iPhone", key: "login",
            granted: nil, asked: now - ago, from: CheckedRow("From", "ops on build-vm"), checkedTitle: CardText.checkedTitle(kind, .iPhone),
            checked: checked, claims: [ClaimRow("Host", Claim("db-02")!)], unknownHostKey: "SHA256:x")))
    }

    private static func help(_ result: HistoryEntry.Result, _ kind: RequestKind = .login, checked: [CheckedRow] = []) -> UnexpectedHelp {
        UnexpectedHelp(entry(result, kind, checked: checked).request, relay: "build-vm", rk: "rk1")
    }

    // MARK: History

    func testTheGroups() {
        let old = HistoryEntry(date: Self.now, .oldLine("12 Dec 09:00:00 Approved login"))
        let page = HistoryPageModel([Self.entry(.approved), old, Self.entry(.denied, rk: "rk2", ago: 86400), HistoryEntry(date: Self.now - 3 * 86400, .event(.paired, "vm"))], time: Self.time)
        XCTAssertEqual(page.groups.map(\.name), ["Today", "Yesterday", "12 Jan 2027", "Before this version"])
        XCTAssertEqual(page.groups.map(\.isOld), [false, false, false, true])
        XCTAssertEqual(page.groups[0].entries.count, 1, "the time of an old line is in its text, so it is not of today")
        XCTAssertEqual(HistoryPageModel(page.entries, rk: "rk2", time: Self.time).entries.map(\.request?.result), [.denied])
        XCTAssertTrue(HistoryPageModel([], time: Self.time).groups.isEmpty)
        XCTAssertEqual(HistoryPageModel((0..<500).map { Self.entry(.approved, ago: Double($0) * 600) }, time: Self.time).groups.reduce(0) { $0 + $1.entries.count }, 500)
    }

    func testOneEntry() throws {
        let e = Self.entry(.denied, ago: 60)
        var p = try XCTUnwrap(EntryPageModel(e, time: Self.time))
        XCTAssertEqual(p.second, "Today, 07:59:00. Nothing was signed.")
        XCTAssertEqual(p.groups.map(\.title), ["Checked on this iPhone"])
        XCTAssertEqual(p.groups[0].rows.map(\.label), ["From", "User"])
        XCTAssertEqual(p.unknownHostKey, "SHA256:x")
        XCTAssertNil(EntryPageModel(e, trusted: ["SHA256:x"], time: Self.time)?.unknownHostKey)
        p = try XCTUnwrap(EntryPageModel(Self.entry(.approved, .commit), time: Self.time))
        XCTAssertEqual(p.groups.map(\.title), ["Checked on this iPhone", "What you sign"], "nobody signs who asked")
        XCTAssertNil(EntryPageModel(HistoryEntry(date: Self.now, .event(.paired, "vm")), time: Self.time))
    }

    /// Only an answer of the relay, or a refusal, says that nothing was signed.
    func testWhatWasSignedIsSaidOnlyWhenItIsKnown() {
        for r in Self.all {
            let says = EntryPageModel(Self.entry(r), time: Self.time)!.second.contains("Nothing was signed") || Self.help(r).first.contains("nothing was signed")
            XCTAssertEqual(says, [.denied, .deniedOn("mac-desk"), .expired, .refused].contains(r), "\(r)")
        }
    }

    /// The time is the main fact of an access, and only an approval has one.
    func testAnAccessSaysItsTime() {
        for (granted, act) in [(3600, "Let build-vm log in for 1 h"), (nil, "An act")] as [(Int?, String)] {
            var e = Self.entry(granted == nil ? .denied : .approved, .access)
            if case .request(var r) = e.content {
                r.granted = granted
                e.content = .request(r)
            }
            XCTAssertEqual(CardText.history(e).title, act)
            XCTAssertEqual(EntryPageModel(e, time: Self.time)?.act, act)
        }
    }

    // MARK: Did not expect this?

    func testTheSteps() {
        let find = "On build-vm, find the program", stop = "On build-vm, stop the agent"
        func titles(_ r: HistoryEntry.Result, _ k: RequestKind, _ rows: [CheckedRow] = []) -> [String] { Self.help(r, k, checked: rows).steps.map(\.title) }
        for r in [HistoryEntry.Result.denied, .expired, .refused, .ended] {
            for k in Self.kinds { XCTAssertEqual(titles(r, k), [find, stop]) }
        }
        for r in [HistoryEntry.Result.approved, .approvedOn("mac-desk"), .notConfirmed, .notKnown] {
            XCTAssertEqual(titles(r, .login, [CheckedRow("Host", "web-01")]), ["On web-01, end the session", find, stop])
            XCTAssertEqual(titles(r, .login), ["On the server, end the session", find, stop], "the host of the command is only reported")
            XCTAssertEqual(titles(r, .commit), ["Do not merge or push it", find, stop])
            XCTAssertEqual(titles(r, .tag), ["Do not merge or push it", find, stop])
            // Taking the key away comes first: it stops new logins at once.
            XCTAssertEqual(titles(r, .access), ["On each server, remove the key", "On each server, end the open sessions", stop])
        }
        XCTAssertEqual(UnexpectedHelp(nil, relay: "build-vm", rk: "rk1").steps.map(\.title), [find, stop])
    }

    func testTheHelpPromisesNothing() {
        for r in Self.all {
            for k in Self.kinds {
                let h = Self.help(r, k), text = "\(h)"
                // It closes only the normal connection, so it is no answer to a copied certificate.
                for word in ["agent-sign-lock", "not checked", "said", "safe", "eported to"] { XCTAssertFalse(text.contains(word), "\(r) \(k): \(word)") }
                XCTAssertEqual(h.claims.count, 1)
            }
        }
        XCTAssertTrue(Self.help(.approved, .access).first.contains("cannot cancel it"))
    }

    func testTheCount() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = Self.utc
        let c = RequestsToday([Self.entry(.approved), Self.entry(.approvedOn("m")), Self.entry(.denied), Self.entry(.approved, rk: "rk2"), Self.entry(.approved, ago: 86400)],
                             rk: "rk1", now: Self.now, calendar: utc)
        XCTAssertEqual(c.text, "3 today, 2 approved")
    }

    // MARK: Commands

    /// Every command stands in a guide, so a change there breaks this test and not the owner's server.
    func testTheGuidesHaveEveryCommand() throws {
        let root = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { u, _ in u.deletingLastPathComponent() }
        let guides = try ["README.md", "relay/README.md", "contrib/README.md", "docs/operations.md"].map { try String(contentsOf: root.appendingPathComponent($0), encoding: .utf8) }.joined()
        let setup = ServerSetup()
        XCTAssertEqual(setup.pages.count, 3)
        let commands = setup.pages.flatMap(\.steps).flatMap(\.commands).map(\.line)
        XCTAssertEqual(ServerSetup.Topic.allCases.map { setup.page($0).topic }, [.relay, .agent, .access])
        for p in setup.pages { XCTAssertLessThanOrEqual(p.steps.count, 5, "a page is short") }
        for c in commands { XCTAssertTrue(guides.contains(c), c) }
        for s in setup.pages.flatMap(\.steps) {
            for v in s.values { XCTAssertTrue(s.commands.contains { $0.line.contains(v.example) }, "\(v.example) is in no command of its step") }
        }
        for s in RelayPageModel.failingHelp("vm").flatMap(\.commands) { XCTAssertTrue(guides.contains(s.line), s.line) }
        XCTAssertTrue(setup.page(.relay).steps.flatMap(\.commands).contains { $0.line.hasSuffix(" qrencode") }, "without it, there is no code to scan")

        XCTAssertTrue(guides.contains(UnexpectedHelp.whoAsked))
        XCTAssertTrue(guides.contains(UnexpectedHelp.endSession))
        // The guide looks at one relay. Here its address is not known.
        XCTAssertTrue(guides.replacingOccurrences(of: " and dst 10.0.0.30", with: "").contains(UnexpectedHelp.sessions))
    }

    func testTheServerSetupUsesTheOwnersKey() {
        let line = ServerSetup(relay: "lab-vm", accessKey: "ecdsa-sha2-nistp256 KEY iphone-agent-sign-ca").page(.access).steps[1].commands[0].line
        XCTAssertTrue(line.hasPrefix("cert-authority,principals=\"agent-sign-lab-vm\","))
        XCTAssertTrue(line.hasSuffix(" ecdsa-sha2-nistp256 KEY iphone-agent-sign-ca"))
        // An iPhone from a store may have no Mac beside it.
        let text = "\(ServerSetup().pages)"
        for word in ["Mac", "cable", "Xcode"] { XCTAssertFalse(text.contains(word), word) }
    }

    /// What goes to the computer: every command of the page, and each other line is a comment.
    func testTheScriptOfAPage() {
        for p in ServerSetup(relay: "vm").pages {
            let lines = p.script.split(separator: "\n").map(String.init)
            XCTAssertEqual(lines.filter { !$0.hasPrefix("# ") }, p.steps.flatMap(\.commands).map(\.line))
            for s in p.steps { XCTAssertTrue(lines.contains { $0.hasSuffix(". " + s.title) }, s.title) }
        }
        // The profile, not only this shell.
        XCTAssertTrue(ServerSetup().page(.agent).script.contains(">> ~/.profile"))
        XCTAssertFalse("\(ServerSetup(words: .mac).pages)".contains("this iPhone"))
    }

    #if canImport(SwiftUI)
    /// The lines are the command: with each break a space or nothing, it is the same again.
    func testACommandIsDrawnAsItIs() {
        for c in ServerSetup().pages.flatMap(\.steps).flatMap(\.commands).map(\.line) {
            for longest in [8, 12, 28, 34] {
                let lines = CommandRow.drawn(c, longest: longest).components(separatedBy: "\n")
                XCTAssertTrue(lines.allSatisfy { $0.count <= longest && !$0.isEmpty }, c)
                XCTAssertEqual(lines.joined().replacingOccurrences(of: " ", with: ""), c.replacingOccurrences(of: " ", with: ""))
            }
        }
    }

    func testWhereACommandBreaks() {
        func lines(_ c: String, _ n: Int) -> [String] { CommandRow.drawn(c, longest: n).components(separatedBy: "\n") }
        let check = "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub"
        XCTAssertEqual(lines(check, 33), ["ssh-keygen -lf", "/etc/ssh/ssh_host_ed25519_key.pub"])
        XCTAssertEqual(lines(check, 28), ["ssh-keygen -lf /etc/ssh/", "ssh_host_ed25519_key.pub"], "never inside of a name")
        XCTAssertEqual(lines("sudo journalctl -u agent-sign -n 50", 24), ["sudo journalctl -u", "agent-sign -n 50"])
        XCTAssertEqual(lines("scp -r relay/dist/agent-sign-*-linux-amd64 build-vm:", 26), ["scp -r relay/dist/", "agent-sign-*-linux-amd64", "build-vm:"])
        XCTAssertEqual(lines("export SSH_AUTH_SOCK=/run/agent-sign/agent.sock", 27), ["export SSH_AUTH_SOCK=/run/", "agent-sign/agent.sock"])
        XCTAssertEqual(lines("a-long-name,another-one", 15), ["a-long-name,", "another-one"])
        XCTAssertEqual(lines("principals=\"agent-sign-build-vm\",x", 28), ["principals=", "\"agent-sign-build-vm\",x"])
        XCTAssertEqual(lines("ssh_host_ed25519_key.pub", 14), ["ssh_host_", "ed25519_", "key.pub"])
        XCTAssertEqual(lines("x AAAABBBBCC", 4), ["x", "AAAA", "BBBB", "CC"])
    }
    #endif
}
