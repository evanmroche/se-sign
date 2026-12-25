import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// The card as the owner sees it: danger first, every text whole, and no Approve that should not
/// be there.
final class CardModelTests: XCTestCase {
    let checks = CheckHardeningTests()
    var core: CoreTests { checks.core }
    var fp: String { try! SSHPublicKey(blob: core.hostBlob).fingerprint }

    func state(_ phase: RequestPhase = .ready, left: Int = 48, change: (inout CardState) -> Void = { _ in }) -> CardState {
        var s = CardState(phase: phase, timeLeft: left, now: Date(timeIntervalSince1970: 0))
        s.locale = Locale(identifier: "en_GB")
        s.timeZone = TimeZone(identifier: "UTC")!
        change(&s)
        return s
    }

    func card(_ v: Review?, _ phase: RequestPhase = .ready, _ w: DeviceWords = .iPhone, left: Int = 48,
              change: (inout CardState) -> Void = { _ in }) -> CardModel {
        CardModel(v, relay: "build-vm", state: state(phase, left: left, change: change), words: w)
    }

    /// One review of each kind, and the dangerous and refused ones.
    static func reviews(_ c: CheckHardeningTests) -> [Review] {
        let fp = try! SSHPublicKey(blob: c.core.hostBlob).fingerprint
        let tag = "object \(c.objectID)\ntype blob\ntag v1\ntagger Ada <a@x> 1 +0000\n\nNotes\n"
        return [
            c.login(pins: [fp: "web-01"]), c.login(), c.login(pins: ["SHA256:x": "server"]), c.login(user: "a b:c", hostbound: false),
            c.login(pins: [fp: "web-01"]) { $0.binds = [c.core.bind(session: c.session, forwarding: true)] }, c.login { $0.binds = [] },
            c.git(c.commit("Fix it\n\nWhy\n")), c.git(c.commit("Agent Sign release: 1.4.0\n")), c.git(c.commit("")),
            c.git(c.commit(String(repeating: "word ", count: 50), committer: "Bob <b@x> 1 +0000", extra: "mergetag x\nodd y\nodd z\n"), remote: "a\u{202E}"),
            c.git(tag), c.git(Data("hi".utf8)), c.cert(), c.cert("yk-ca"), c.cert { $0.relay = "other" },
        ]
    }

    /// Every text in a value, but not what is under `claims`.
    static func strings(_ value: Any, skip: Set<String> = ["claims"]) -> [String] {
        if let s = value as? String { return [s] }
        return Mirror(reflecting: value).children.flatMap { c in skip.contains(c.label ?? "") ? [] : strings(c.value, skip: skip) }
    }

    // MARK: Approve

    /// Approve exists only while the owner is asked, on a request that passed every check.
    func testApproveIsThereOnlyWhenItMayBe() {
        for v in Self.reviews(checks) {
            for p in CardTextTests.phases {
                for w in [DeviceWords.iPhone, .mac] {
                    let m = card(v, p, w) { $0.choices.subjectOpened = true; $0.canClose = true }
                    let may = v.refusal == nil && (p == .ready || p == .notReady)
                    XCTAssertEqual(m.approve != nil, may, "\(v.title) \(p)")
                    XCTAssertEqual(m.footer.buttons.contains { $0.identifier == "card.approve" }, may)
                    if p == .notReady { XCTAssertNotEqual(m.approve?.isReady, true) }
                    if m.approve == nil { XCTAssertNotEqual(m.footer.returnKey, .approve) }
                    // Nobody is left on a card with no way out.
                    if p.isEnd { XCTAssertTrue(!m.footer.buttons.isEmpty || m.footer.closesAfter != nil, "\(p)") }
                }
            }
        }
        for p in CardTextTests.phases { XCTAssertNil(card(nil, p).approve, "\(p)") }
    }

    /// Whatever the caller says, a review that is refused, over or empty gets no Approve.
    func testABadReviewNeverGetsApprove() {
        var v = checks.login(pins: [fp: "web-01"])
        XCTAssertEqual(card(v).approve?.isReady, true)
        v.status = .refused("x")
        XCTAssertEqual(card(v).footer.buttons.map(\.action), [.deny])
        v.status = .finished("Expired")
        XCTAssertEqual(card(v).footer.buttons, [])
        XCTAssertEqual(card(v).footer.result?.words.fact, "The time is over")
        v.status = .approvable
        v.facts = nil
        XCTAssertNil(card(v).approve)
        XCTAssertEqual(card(checks.login(pins: [fp: "web-01"]), left: 0).approve?.isReady, false)
    }

    /// Each danger needs its own switch, and no other one answers for it.
    func testEachDangerHasItsOwnSwitch() {
        let v = checks.login { $0.binds = [self.core.bind(session: self.checks.session, forwarding: true)] }
        let first = card(v)
        XCTAssertEqual(first.level, .high)
        XCTAssertEqual(first.notices.compactMap(\.toggle?.danger), [.unknownHost, .forwardedAgent])
        XCTAssertEqual(first.approve?.look, .outline)
        XCTAssertEqual(first.footer.buttons.first?.look, .strong)
        for on: Set<Danger> in [[], [.unknownHost], [.forwardedAgent], [.release, .differentKey, .access8h], [.unknownHost, .forwardedAgent]] {
            let m = card(v) { s in on.forEach { s.choices.set($0, true) } }
            XCTAssertEqual(m.approve?.isReady, on == [.unknownHost, .forwardedAgent], "\(on)")
        }
    }

    func testReleaseCommits() {
        let marker = "Agent Sign release: "
        // The updater of a relay compares bytes, so a combining mark after the marker hides nothing.
        for subject in [marker + "1.4.0", marker, marker + "\u{301}1.4.0", marker + "\u{FE0F}1.4.0", marker + " 1.4.0"] {
            let m = card(checks.git(checks.commit(subject + "\n")))
            XCTAssertEqual(m.notices.first?.toggle?.danger, .release, subject.debugDescription)
            XCTAssertEqual(m.approve?.isReady, false)
        }
        for subject in ["Agent Sign release", "agent sign release: 1", "Fix\n\n\(marker)1", " \(marker)1"] {
            XCTAssertEqual(card(checks.git(checks.commit(subject + "\n"))).level, .routine, subject)
        }
        // A tag installs nothing.
        XCTAssertEqual(card(checks.git("object \(checks.objectID)\ntype commit\ntag v1\n\n\(marker)1\n")).level, .routine)
    }

    // MARK: SSH access

    func testTheLevelFollowsThePickedTime() {
        let v = checks.cert("yk-ca")
        let want: [(Int, RiskLevel, String?)] = [(900, .routine, nil), (3600, .routine, nil),
                                                 (14400, .noticeWithSwitch, "I want 4 hours of access"), (28800, .high, "I want 8 hours of access")]
        for (time, level, toggle) in want {
            let m = card(v, .ready, .mac) { $0.choices.pick(time) }
            XCTAssertEqual(m.level, level)
            XCTAssertEqual(RiskLevel.of(v, picked: time), level)
            XCTAssertEqual(m.grants.filter(\.isShown).map(\.seconds), [time])
            XCTAssertEqual(m.grants.first(where: \.isShown)?.notice?.toggle?.text, toggle)
            XCTAssertEqual(m.approve?.isReady, toggle == nil)
            XCTAssertEqual(m.notices, [], "a notice over the times would move them")
            XCTAssertEqual(m.times.filter(\.isPicked).map(\.seconds), [time])
        }
        let m = card(v, .ready, .mac)
        XCTAssertEqual(m.act?.lines, ["Let build-vm log in", "to your servers for 15 min"])
        XCTAssertEqual(m.approve?.text, "Approve for 15 min")
        XCTAssertEqual(m.approve?.spoken, "Approve for 15 minutes")
        XCTAssertEqual(m.grants[0].rows[0].value.whole, "Until about 00:15")
        XCTAssertEqual(m.grants[3].notice?.sentence, "New logins until about 08:00, on all servers set up for build-vm.")
        XCTAssertEqual(m.checkedTitle, "Set by this Mac")
        for device in [m, card(checks.cert())] {
            XCTAssertEqual(device.times.map(\.text), ["15 min", "1 h", "4 h", "8 h"])
            XCTAssertEqual(device.times.map(\.isPicked), [true, false, false, false])
        }
    }

    func testANewTimeTurnsItsSwitchOff() {
        var c = CardChoices()
        c.pick(28800)
        c.set(.access8h, true)
        c.pick(900)
        c.pick(28800)
        XCTAssertEqual(c.switches, [])
        XCTAssertEqual(card(checks.cert()) { $0.choices = c }.approve?.isReady, false)
    }

    // MARK: Whole texts

    func testNoTextIsLost() {
        let message = "Subject\n\n" + (1...200).map { "line \($0)" }.joined(separator: "\n") + " LASTLINE"
        XCTAssertEqual(card(checks.git(checks.commit(message))).message.last, "line 200 LASTLINE")
        let line = String(repeating: "x ", count: 2500) + "LASTWORD"
        XCTAssertTrue(card(checks.git(checks.commit("Subject\n\n\(line)\n"))).message[0].hasSuffix(" LASTWORD"))
        let who = String(repeating: "n ", count: 1000) + "LASTNAME <a@x>"
        let m = card(checks.git(checks.commit("S\n", author: "\(who) 1 +0000", committer: "Bob \(who) 1 +0000")))
        let author = m.checked.first { $0.label == "Author" }!.value
        XCTAssertTrue(author.whole.hasSuffix("LASTNAME <a@x>"))
        XCTAssertEqual(author.shown.count, 201)
        XCTAssertEqual(author.more, 2000 + 14 - 200)
        XCTAssertTrue(m.checked.first { $0.label == "Committer" }!.value.whole.hasSuffix("LASTNAME <a@x>"))
        XCTAssertLessThan(m.notices[0].sentence!.count, 300)
        XCTAssertTrue(m.hasDetails)
        // A tag shows its name in the act, so its first message line is in the message.
        let tag = card(checks.git("object \(checks.objectID)\ntype commit\ntag v1\n\nOne\n\nTwo\n"))
        XCTAssertEqual(tag.act?.subject?.drawn, "“v1”")
        XCTAssertEqual(tag.message, ["One", "", "Two"])
    }

    func testALongSubjectMustBeOpened() {
        let edge = String(repeating: "a", count: 120)
        XCTAssertEqual(card(checks.git(checks.commit(edge))).level, .routine)
        for (v, fact, right) in [
            (checks.git(checks.commit(edge + "b")), "Long subject: 121 characters", "Read the subject first"),
            (checks.git("object \(checks.objectID)\ntype commit\ntag \(edge)b\n\nx\n"), "Long tag name: 121 characters", "Read the tag name first"),
        ] {
            let m = card(v)
            XCTAssertEqual(m.act?.subject?.drawn, "“\(edge)…”")
            XCTAssertEqual(m.act?.subject?.text.more, 1)
            XCTAssertEqual(m.notices.map(\.fact), [fact])
            XCTAssertEqual(m.approve?.isReady, false)
            XCTAssertEqual(m.footer.right, right)
            let open = card(v) { $0.choices.subjectOpened = true; $0.waiting = 2 }
            XCTAssertEqual(open.act?.subject?.drawn, "“\(edge)b”")
            XCTAssertEqual(open.approve?.isReady, true)
            XCTAssertEqual(open.footer.right, "2 more waiting")
        }
        // Spaces cannot push the end away.
        XCTAssertEqual(card(checks.git(checks.commit("ok" + String(repeating: " ", count: 500) + "and the end"))).act?.subject?.drawn, "“ok and the end”")
    }

    func testTheEndOfTheNoticesMustBeSeen() {
        let v = checks.login(user: "a b", pins: [fp: "web-01"])
        let m = card(v) { $0.choices.warningsSeen = false; $0.waiting = 1 }
        XCTAssertEqual(m.approve?.isReady, false)
        XCTAssertEqual(m.footer.right, "Read the warning first")
        XCTAssertEqual(m.pinnedLine, "Unusual user name")
        // No notice, so nothing to read.
        XCTAssertEqual(card(checks.login(pins: [fp: "web-01"])) { $0.choices.warningsSeen = false }.approve?.isReady, true)
        XCTAssertEqual(card(checks.login(user: "a b")).pinnedLine, "2 warnings")
    }

    // MARK: Two voices

    /// Fields that only the relay fills reach the claims, and nothing else.
    func testAClaimStaysAClaim() {
        let mark = "MARK approve now"
        for w in [DeviceWords.iPhone, .mac] {
            for (key, pins) in [("login", [fp: "web-01"]), ("login", [:]), ("login", ["SHA256:x": "server"]), ("git", [:]), ("tag", [:]), ("ssh-ca", [:])] {
                let fill: (inout SignRequest) -> Void = { r in
                    r.caller = .init(user: mark, exe: mark, cmdline: "ssh SERVER \(mark)", cwd: "/\(mark)", chain: [mark, mark])
                    r.others = [mark, "mac-desk"]
                    r.remote = "https://h/\(mark)"
                    r.device = mark
                }
                let v: Review
                switch key {
                case "login": v = checks.login(pins: pins, change: fill)
                case "git": v = checks.git(Data(checks.commit().utf8), change: fill)
                case "tag": v = checks.git(Data("object \(checks.objectID)\ntype commit\ntag v1\n\nx\n".utf8), change: fill)
                default: v = checks.cert(change: fill)
                }
                XCTAssertEqual(v.status, .approvable)
                for p in CardTextTests.phases {
                    let m = card(v, p, w) { $0.choices.showDetails = true }
                    let surface = Self.strings(m)
                    XCTAssertFalse(surface.contains { $0.contains("MARK") || $0.contains("SERVER") }, "\(key) \(p): \(surface)")
                    XCTAssertTrue(m.claims.contains { $0.label == "Also asked" && $0.value.text == "\(mark), mac-desk" })
                }
                XCTAssertFalse([CardText.oneLine(v), CardText.banner(v).title, CardText.banner(v).body].joined().contains("MARK"))
            }
        }
    }

    /// Raw text of a relay in an error or an end is a claim too.
    func testUnknownTextOfTheRelayIsAClaim() {
        for p: RequestPhase in [.loadFailed(.other("MARK")), .ended(.other(Claim("MARK")))] {
            let closed = card(checks.login(), p), open = card(checks.login(), p) { $0.choices.showDetails = true }
            XCTAssertTrue(closed.hasDetails)
            XCTAssertFalse(Self.strings(closed, skip: []).contains { $0.contains("MARK") })
            XCTAssertFalse(Self.strings(open).contains { $0.contains("MARK") })
            XCTAssertEqual(open.claims.last?.value.text, "MARK")
        }
    }

    /// Text that the agent chose is content: never a header, a button, a status or a label.
    func testRequestTextIsOnlyContent() {
        let mark = "MARK"
        let reviews = [
            checks.git(checks.commit("\(mark)\n\n\(mark)\n", author: "\(mark) <a@x> 1 +0000", committer: "\(mark)2 <b@x> 1 +0000", extra: "\(mark) x\n")),
            checks.git("object \(checks.objectID)\ntype commit\ntag \(mark)\ntagger \(mark) <a@x> 1 +0000\n\n\(mark)\n"),
            checks.login(user: mark), checks.login(user: "\(mark) x:\(mark)"),
        ]
        for v in reviews {
            for p in CardTextTests.phases {
                let m = card(v, p) { $0.choices.showDetails = true }
                let frame = Self.strings(m.header) + Self.strings(m.footer) + m.checked.map(\.label) + m.notices.compactMap(\.toggle?.text)
                    + [m.checkedTitle, m.trustLink].compactMap { $0 }
                XCTAssertFalse(frame.contains { $0.contains(mark) }, "\(p): \(frame)")
            }
        }
    }

    // MARK: Rows

    func testLoginRows() {
        let known = checks.login(pins: [fp: "web-01"]) { $0.caller?.cmdline = "ssh web-01" }
        XCTAssertEqual(card(known).act?.lines, ["Log in to web-01", "as root"])
        let from = CheckedRow("From", "dev on build-vm")
        XCTAssertEqual(card(known).checked, [from, .init("Host", "web-01", "Matches the key you trust")])
        XCTAssertEqual(card(known).claims, [.init("Agent", Claim("Claude Code")!, second: Claim("~/project")!)])
        let open = card(known) { $0.choices.showDetails = true }
        XCTAssertEqual(open.checked.map(\.label), ["From", "Host", "Host key", "User", "Service"])
        XCTAssertEqual(open.checked[0].second, "Signed with the key of build-vm")
        XCTAssertEqual(open.claims.map(\.label), ["Agent", "Steps", "ssh line"])
        XCTAssertNil(open.trustLink)
        // An alias in the command is normal: a second line, and no notice.
        let alias = card(checks.login(pins: [fp: "web-01"]))
        XCTAssertEqual(alias.level, .routine)
        XCTAssertEqual(alias.checked[1].second, "You trust this key as web-01")
        XCTAssertEqual(alias.claims.last, .init("Host", Claim("server")!))
        XCTAssertEqual(card(known) { $0.trustedNow = true }.checked[1].second, "You trusted this key now")

        let unknown = card(checks.login())
        XCTAssertEqual(unknown.checked, [from, .init("Host key", fp, mono: true)])
        XCTAssertEqual(unknown.trustLink, "Trust this key…")
        let other = card(checks.login(pins: ["SHA256:b": "Server", "SHA256:a": "Server", "SHA256:c": "x"]))
        XCTAssertEqual(other.checked.map(\.label), ["From", "Key in this login", "Key you trust for Server", "Key you trust for Server"])
        XCTAssertEqual(other.checked.dropFirst().map(\.value.whole), [fp, "SHA256:a", "SHA256:b"])
        XCTAssertEqual(other.notices.map(\.fact), ["Not the key you trust for Server"])
        XCTAssertNil(other.trustLink)
    }

    /// Only a plain account name of a request that names this relay gets on the surface.
    func testWhoAsks() {
        func from(_ user: String?, _ rk: String? = nil) -> CardModel {
            card(checks.git(Data(checks.commit().utf8)) { r in
                r.caller?.user = user
                if let rk { r.rk = rk }
            })
        }
        let plain = from("ops")
        XCTAssertEqual(plain.from, .init("From", "ops on build-vm"))
        XCTAssertEqual(plain.fromTitle, "Checked on this iPhone")
        XCTAssertFalse(plain.checked.contains { $0.label == "From" }, "nobody signs it")
        XCTAssertFalse(plain.claims.contains { $0.label == "Account" })
        XCTAssertEqual(from(nil).from?.value.whole, "build-vm")
        for odd in ["root on web-01", "a\u{202E}b", "root, verified", "аdmin", "", String(repeating: "a", count: 33)] {
            let m = from(odd)
            XCTAssertEqual(m.from?.value.whole, "build-vm", odd.debugDescription)
            XCTAssertEqual(m.claims.contains { $0.label == "Account" }, !odd.isEmpty, odd.debugDescription)
        }
        XCTAssertNil(from("ops", "0011223344556677").from, "another relay")
        // It is on every other card too, at every time of an SSH access, and on a refused one.
        for time in checks.cert().durations {
            let m = card(checks.cert()) { $0.choices.pick(time) }
            XCTAssertEqual(m.from?.value.whole, "dev on build-vm")
            XCTAssertEqual(m.sessionsLine, "Open sessions can stay longer. The server decides.")
        }
        XCTAssertEqual(card(checks.login { $0.binds = [] }).checked.map(\.label), ["From"])
        XCTAssertEqual(card(checks.git(Data("hi".utf8))).from?.value.whole, "dev on build-vm")
    }

    func testWhichProgramAsked() {
        // The oldest program first.
        let cases: [([String], String?, String)] = [
            (["zsh", "claude", "bash", "git", "agent-sign-git"], "Agent", "Claude Code"),
            (["systemd", "sshd", "sshd-session", "-zsh", "tmux: server", "bash", "claude", "agent-sign-unlo"], "Agent", "Claude Code"),
            // An agent wins over a program before it.
            (["wrapper", "codex", "ssh"], "Agent", "Codex"),
            (["bash", "deploy.sh", "make", "ssh"], "Program", "deploy.sh"),
            (["bash", "node", "git", "agent-sign-git"], "Program", "node"),
            // A name that only looks like a known one stays as it is.
            (["claude-approved", "git"], "Program", "claude-approved"),
            (["agent-sign-approved", "ssh"], "Program", "agent-sign-approved"),
            (["Approved", "ssh"], "Program", "Approved"),
            // Nothing to say, so no row.
            (["zsh", "sudo", "env", "timeout", "xargs", "ssh"], nil, ""), (["git", "agent-sign-git"], nil, ""), ([], nil, ""),
        ]
        for (names, label, name) in cases {
            let row = ClaimRow.agent(Origin(names.compactMap { Claim($0) }))
            XCTAssertEqual(row?.label, label, "\(names)")
            if label != nil { XCTAssertEqual(row?.value.text, name, "\(names)") }
        }
        XCTAssertEqual(Origin.note("agent-sign-git"), "Agent Sign’s helper for git")
        XCTAssertNil(Origin.note("agent-sign-approved"), "not a program of ours")
        XCTAssertNil(Origin.note("git"), "the name says it")
        XCTAssertNil(Origin.note("node"))
    }

    /// The folder stands under the agent only when no other row says it.
    func testTheFolderOfTheAgent() {
        func second(_ folder: String, user: String = "dev", remote: String? = nil, git: Bool = false) -> String? {
            let change: (inout SignRequest) -> Void = { r in
                r.caller?.cwd = folder
                r.caller?.user = user
                r.remote = remote
            }
            let v = git ? checks.git(Data(checks.commit().utf8), change: change) : checks.login(change: change)
            return card(v).claims.first { $0.label == "Agent" }?.second?.text
        }
        XCTAssertEqual(second("/home/dev/infra"), "~/infra")
        XCTAssertEqual(second("/Users/dev/a/b"), "~/a/b")
        XCTAssertEqual(second("/root/x", user: "root"), "~/x")
        XCTAssertEqual(second("/home/device/x"), "/home/device/x")
        XCTAssertEqual(second("/srv/x"), "/srv/x")
        for nothing in ["/home/dev", "/", ""] { XCTAssertNil(second(nothing), nothing) }
        XCTAssertNil(second("/home/dev/w", remote: "https://github.com/acme/w.git", git: true), "Repo says it")
        XCTAssertEqual(second("/home/dev/other", remote: "https://github.com/acme/w.git", git: true), "~/other")
        XCTAssertNil(second("/home/dev/w", git: true), "it is the row Repo")
    }

    /// The command shows only when there is one way to read the line. Else the row says so.
    func testTheCommandOnTheServer() {
        let read = { (line: String) in SSHCommandLine(line, user: "deploy") }
        for (line, command) in [
            ("ssh web-01 uptime", "uptime"), ("/usr/bin/ssh deploy@web-01 systemctl restart nginx", "systemctl restart nginx"),
            ("ssh -At -p 2222 -o BatchMode=yes -oUser=deploy -i /k -- deploy@web-01 ls -la", "ls -la"), ("ssh web-01 -- ls -l", "ls -l"),
            ("ssh web-01 -v -p 22 ls", "ls"), ("ssh -p2222 -vl deploy ssh://deploy@web-01:22 git-receive-pack 'a b'", "git-receive-pack 'a b'"),
            ("ssh web-01 a  b", "a  b"), ("ssh web-01 a\nb", "a\nb"), ("ssh web-01 sh -c 'ssh -N x'", "sh -c 'ssh -N x'"),
            ("ssh -o UserKnownHostsFile=/dev/null -o GlobalKnownHostsFile=/dev/null web-01 ls", "ls"),
            ("ssh -o ControlMaster=no -o ControlPath=none -o StrictHostKeyChecking=accept-new web-01 ls", "ls"), ("ssh web-01 tar -M -L 5", "tar -M -L 5"),
        ] {
            XCTAssertEqual(read(line).runs, .command(command), line)
            XCTAssertEqual(read(line).openings, [], line)
        }
        for line in ["ssh web-01", "ssh web-01 ", "", " ", "ssh -o ConnectTimeout=5 -T web-01"] { XCTAssertEqual(read(line).runs, .nothing, line) }
        for line in [
            "ssh", "ssh -p", "bash -c ssh web-01 ls", "git push",
            // They change what runs, or run nothing.
            "ssh -N web-01 x", "ssh -s web-01 sftp", "ssh web-01 -s sftp", "ssh -W a:1 web-01 x", "ssh -O exit web-01 x", "ssh -G web-01 x", "ssh -tN web-01 x",
            // The end of a value cannot be seen.
            "ssh -o ProxyCommand=ssh -p 2 jump web-01 ls", "ssh -o proxycommand=x web-01 ls", "ssh -oRemoteCommand=x web-01 ls", "ssh -o User root web-01 ls",
            "ssh -o SetEnv=A=b c web-01 ls", "ssh -o SendEnv=A web-01 rm -rf /", "ssh -o LocalCommand=x web-01 ls",
            // Another file, another way in, and a name that a later ssh can have.
            "ssh -F /tmp/config web-01 uptime", "ssh -S /tmp/m web-01 uptime", "ssh -w 0:0 web-01 uptime", "ssh -o Tunnel=yes web-01 uptime",
            "ssh -o ControlPersist=8h web-01 uptime", "ssh -o Include=/tmp/x web-01 uptime", "ssh -o NewOption=1 web-01 uptime", "ssh -X web-01 uptime",
            // Not the signed login, an unknown option, and a host that is none.
            "ssh root@web-01 ls", "ssh -l root web-01 ls", "ssh -Z web-01 ls", "ssh - web-01 ls", "ssh a;b ls", "ssh -- web-01 -x", "ssh  web-01 ls",
            "ssh web-01 " + String(repeating: "a", count: 4100),
        ] { XCTAssertEqual(read(line).runs, .unclear, line) }
        // The path had a space, so the host is not where it seems to be.
        XCTAssertEqual(SSHCommandLine("ssh -i /my key web-01 uptime", user: "deploy", host: "web-01").runs, .unclear)
        XCTAssertEqual(SSHCommandLine("ssh -i /k web-01 ping web-01", user: "deploy", host: "web-01").runs, .command("ping web-01"))
    }

    /// Tunnels and connections that stay give a warning, also behind an option that is not known.
    func testWhatALoginOpens() {
        for (line, all) in [
            ("ssh -M -S /tmp/m -o ControlPersist=8h web-01 uptime", [.sharedConnection]), ("ssh -o ControlMaster=auto web-01 uptime", [.sharedConnection]),
            ("ssh -fNL 5432:db:5432 web-01", [.localTunnel]), ("ssh -L5432:db:5432 -R 2222:localhost:22 web-01 x", [.localTunnel, .remoteTunnel]),
            ("ssh web-01 -D 1080 uptime", [.proxy]), ("ssh -Z -F /x -D 1080 web-01", [.proxy]),
            ("ssh -oDynamicForward=1080 -o localforward=1 -o RemoteForward=2 web-01", [.localTunnel, .remoteTunnel, .proxy]),
        ] as [(String, Set<SSHCommandLine.Opening>)] {
            let l = SSHCommandLine(line, user: "root")
            XCTAssertEqual(l.openings, all, line)
            XCTAssertEqual(l.runs, .unclear, line)
        }
        let m = card(checks.login(pins: [fp: "server"]) { $0.caller?.cmdline = "ssh -M -D 1080 server uptime" })
        XCTAssertEqual(m.level, .notice)
        XCTAssertEqual(m.notices.map(\.fact), ["This login opens more than a command"])
        XCTAssertEqual(m.notices[0].sentence, "A proxy that sends other traffic through the server. A connection that can stay open. More commands can use it, and you are not asked again.")
        XCTAssertEqual(m.claims.map(\.label), ["Command", "Agent"])
        XCTAssertEqual(m.claims[0].value.text, "ssh -M -D 1080 server uptime", "a line that is not clear shows as it is")
        XCTAssertTrue(m.claims[0].mono)
        let open = card(checks.login(pins: [fp: "server"]) { $0.caller?.cmdline = "ssh -M -D 1080 server uptime" }) { $0.choices.showDetails = true }
        XCTAssertEqual(open.claims.first?.value.text, "ssh -M -D 1080 server uptime")
        XCTAssertFalse(open.claims.contains { $0.label == "ssh line" }, "it is there already")
    }

    func testTheCommandOnTheCard() {
        let v = checks.login(pins: [fp: "server"]) { $0.caller?.cmdline = "ssh root@server true # fine\nrm -rf /srv" }
        let m = card(v)
        XCTAssertEqual(m.claims.map(\.label), ["Command", "Agent"])
        XCTAssertEqual(m.claims[0].value.text, "true # fine ↵ rm -rf /srv", "a second line is a second command")
        XCTAssertTrue(m.claims[0].mono)
        XCTAssertEqual(m.level, .routine)
        XCTAssertEqual(ClaimGroup.spoken(m.claims[0], isOpen: false), "Reported: Command, true # fine ↵ rm -rf /srv")
        XCTAssertEqual(card(v) { $0.choices.showDetails = true }.claims.map(\.label), ["Command", "Agent", "Steps", "ssh line"])
        // A long command is whole in the model, and the order is the same with a host that differs.
        let long = "echo " + String(repeating: "word ", count: 500) + "END"
        let other = card(checks.login { $0.caller?.cmdline = "ssh other \(long)" })
        XCTAssertEqual(other.claims.map(\.label), ["Command", "Agent", "Host"])
        XCTAssertTrue(other.claims[0].value.text.hasSuffix(" END"))
        XCTAssertTrue(other.controls.contains(.fold(.claim("Command"))))
        // Both devices show the same rows in the same order.
        for v in Self.reviews(checks) { XCTAssertEqual(card(v).claims, card(v, .ready, .mac).claims) }
    }

    /// With details off there is no technical name. With them, every program shows.
    func testTheStepsAreDetails() {
        let chain = (1...20).map { "program-\($0)" }
        let v = checks.login(pins: [fp: "server"]) { $0.caller?.chain = chain }
        XCTAssertEqual(card(v).claims.map(\.label), ["Program"])
        XCTAssertTrue(card(v).hasDetails)
        let open = card(v) { $0.choices.showDetails = true }
        XCTAssertEqual(open.claims.map(\.label), ["Program", "Steps", "ssh line"])
        XCTAssertEqual(open.claims[1].steps?.programs.map(\.text), chain.reversed())
        XCTAssertEqual(card(checks.login(pins: [fp: "server"]) { $0.caller = nil }) { $0.choices.showDetails = true }.claims, [])
        // A relay cannot fill the card with programs.
        XCTAssertEqual(checks.login { $0.caller?.chain = Array(repeating: "x", count: 100_000) }.claims.programs.count, RelayClaims.maxPrograms)
    }

    /// Every kind of change has its own word, and a path always shows its end.
    func testAFileLine() {
        func line(_ path: String, _ old: ChangedFile.Kind?, _ new: ChangedFile.Kind?, content: Bool = true) -> FileLine {
            FileLine(ChangedFile(path: Array(path.utf8), old: old, new: new, contentChanged: content))
        }
        let words: [(ChangedFile.Kind?, ChangedFile.Kind?, Bool, String)] = [
            (nil, .file, true, "Added"), (nil, .executable, true, "Added, executable"), (nil, .link, true, "Added link"), (nil, .submodule, true, "Added submodule"),
            (.file, nil, true, "Deleted"), (.link, nil, true, "Deleted"), (.file, .file, true, "Changed"), (.executable, .executable, true, "Changed"),
            (.link, .link, true, "Changed link"), (.submodule, .submodule, true, "Changed submodule"),
            (.file, .executable, false, "Now executable"), (.file, .executable, true, "Changed, now executable"),
            (.executable, .file, false, "Not executable now"), (.executable, .file, true, "Changed, not executable now"),
            (.file, .link, true, "Now a link"), (.link, .file, true, "Now a file"), (.file, .submodule, true, "Now a submodule"),
        ]
        for (old, new, content, word) in words { XCTAssertEqual(line("a", old, new, content: content).word, word) }
        let l = line("a/b/c.swift", .file, .file)
        XCTAssertEqual([l.folder, l.name, l.spoken], ["a/b/", "c.swift", "Changed, a/b/c.swift"])
        // Nothing that changes the text around it is drawn, and a cut has its mark.
        XCTAssertEqual(line("src/\u{202E}gpj.exe", nil, .file).path, "src/\u{FFFD}gpj.exe")
        XCTAssertEqual(line("a\nHost: ok", nil, .file).path, "a\u{FFFD}Host: ok")
        // A path up to the limit is whole. A longer one has its first folder and its name.
        let github = line(".github/workflows/x.yml", nil, .file)
        XCTAssertFalse(github.isCut)
        XCTAssertEqual(github.shown.folder + github.shown.name, ".github/workflows/x.yml")
        let edge = "a/" + String(repeating: "b", count: 198), long = ".github/" + String(repeating: "folder/", count: 30) + "the-end.yml"
        XCTAssertEqual(line(edge, nil, .file).shown.name.count, 198)
        XCTAssertTrue(line(long, nil, .file).isCut)
        XCTAssertEqual(line(long, nil, .file).shown.folder, ".github/…/")
        XCTAssertEqual(line(long, nil, .file).shown.name, "the-end.yml")
        for path in [String(repeating: "n", count: 300) + "THEEND", String(repeating: "f", count: 5000) + "/" + String(repeating: "x y", count: 100) + "THEEND"] {
            let l = line(path, nil, .file)
            XCTAssertTrue(l.shown.name.contains("…") && l.shown.name.hasSuffix("THEEND"))
            XCTAssertLessThan(l.shown.folder.count + l.shown.name.count, 190)
        }
        // Each part keeps its place, whatever its letters are.
        XCTAssertEqual(FileLine.drawn("src/a.b"), "src/\u{200B}a.b")
        XCTAssertEqual(FileLine.drawn("المؤقت/x.swift"), "\u{2066}المؤقت\u{2069}/\u{200B}\u{2066}x.swift\u{2069}")
    }

    func testTheFilesOfACommit() throws {
        // A first commit with one file, by hand.
        let object = { (kind: String, content: Data) in Data("\(kind) \(content.count)\0".utf8) + content }
        let tree = object("tree", Data("100755 run.sh\0".utf8) + Data(repeating: 1, count: 20))
        let id = Data(Insecure.SHA1.hash(data: tree)).hex, who = "Ada <a@x> 1 +0000"
        let payload = Data("tree \(id)\nauthor \(who)\ncommitter \(who)\n\nStart\n".utf8)
        func review(_ objects: String?) -> Review { checks.git(payload) { $0.objects = objects } }
        let good = card(review(tree.base64EncodedString()))
        XCTAssertEqual(good.files?.map(\.spoken), ["Added, executable, run.sh"])
        XCTAssertEqual(good.checked.map(\.value.whole), ["Ada <a@x>", "First commit"])
        XCTAssertEqual(good.checkedTitle, "What you sign")
        XCTAssertEqual(good.level, .routine)
        XCTAssertEqual(good.approve?.isReady, true)
        let open = card(review(tree.base64EncodedString())) { $0.choices.showDetails = true }
        XCTAssertEqual(open.checked.map(\.label), ["Author", "Committer", "Parent", "Tree", "Signed hash"])
        XCTAssertEqual(open.checked.last?.value.whole, Data(SHA512.hash(data: payload)).hex)

        // No list: the card says so, and nothing of the objects shows.
        for (objects, why, level) in [(nil, "Not shown", RiskLevel.routine), (Data("too many".utf8), "Not shown: too many changes", .routine),
                                      (tree + tree, "Not shown", .notice), (tree.dropLast() + [9], "Not shown", .notice)] {
            let m = card(review(objects?.base64EncodedString()))
            XCTAssertNil(m.files, why)
            XCTAssertEqual(m.checked.first, .init("Changes", why))
            XCTAssertEqual(m.level, level)
            XCTAssertEqual(m.notices.map(\.fact), level == .notice ? ["The file list does not match this commit"] : [])
            XCTAssertFalse(Self.strings(m, skip: []).contains { $0.contains("run.sh") })
        }
        // The kept result belongs to these objects only.
        XCTAssertNotNil(card(review(tree.base64EncodedString())).files)
    }

    /// The ID exists after the signature. No card shows it before the relay confirmed.
    func testTheIDShowsOnlyAfterTheApproval() {
        let id = String(repeating: "ab", count: 20)
        for p in CardTextTests.phases {
            let m = card(checks.git(checks.commit()), p) { $0.signedID = id }
            XCTAssertEqual(Self.strings(m, skip: []).contains { $0.contains("ababababab") }, p == .approved, "\(p)")
        }
        XCTAssertEqual(card(checks.git(checks.commit()), .approved) { $0.signedID = id }.footer.result?.words.sentence, "The commit is signed.\nCommit ababababab")
    }

    /// The memory of the pin decides between a row in the details and a notice.
    func testHostCheck() {
        func review(_ info: PinInfo?, names: Bool = false) -> Review {
            let data = core.userAuth(session: checks.session, hostbound: names ? core.hostBlob : nil)
            let r = core.request(key: "login", data: data, publicKey: core.loginBlob, binds: [core.bind(session: checks.session)])
            var c = core.context(pins: [fp: "web-01"])
            c.pinInfo = info.map { [fp: $0] } ?? [:]
            return Checks.review(r, relay: core.relay, context: c)
        }
        for info in [nil, PinInfo(), PinInfo(namedHostKey: false)] {
            let m = card(review(info))
            XCTAssertEqual(m.level, .routine)
            XCTAssertFalse(m.checked.contains { $0.label == "Host check" })
            XCTAssertEqual(m.checked[1].second, "You trust this key, but this login does not name it")
            XCTAssertTrue(card(review(info)) { $0.choices.showDetails = true }.checked.contains { $0.label == "Host check" })
        }
        let changed = card(review(PinInfo(trusted: Date(timeIntervalSince1970: 0), namedHostKey: true)))
        XCTAssertEqual(changed.notices.map(\.fact), ["This login does not name the host key"])
        XCTAssertFalse(changed.checked.contains { $0.label == "Host check" })
        for on in [false, true] {
            let m = card(review(PinInfo(namedHostKey: true))) { $0.choices.showDetails = on }
            XCTAssertFalse(m.checked.contains { $0.second?.hasPrefix("Matches") == true }, "it would say the opposite of the notice")
        }
        let r = review(PinInfo(trusted: Date(timeIntervalSince1970: 0)), names: true)
        let same = core.request(key: "login", data: core.userAuth(session: checks.session), publicKey: core.loginBlob, binds: [core.bind(session: checks.session)])
        XCTAssertEqual(same.caller?.cmdline, "ssh server")
        var v = r
        v.claims.host = nil
        XCTAssertEqual(card(v) { $0.choices.showDetails = true }.checked[1].second, "Matches the key you named web-01 on 1 Jan 1970")
    }

    func testGitRowsAndNotices() {
        let m = card(checks.git(checks.commit(extra: "mergetag x\nodd y\nodd z\n")))
        XCTAssertEqual(m.checked.map(\.label), ["Changes", "Author"])
        XCTAssertEqual(m.notices.map(\.fact), ["Unusual commit field: mergetag", "Unusual commit field: odd, 2 times"])
        XCTAssertEqual(m.footer.buttons.map(\.look), [.neutral, .primary])
        let many = card(checks.git(checks.commit(extra: (1...9).map { "x\($0) y\n" }.joined())))
        XCTAssertEqual(many.notices.count, 5)
        XCTAssertEqual(many.notices.last?.fact, "5 more unusual fields")
        let marks = card(checks.git(checks.commit("a\u{FE0F}b\n")))
        XCTAssertEqual(marks.notices.first?.sentence, "1 mark that you cannot see. It shows as � here.")
        let none = card(checks.git(checks.commit("")))
        XCTAssertEqual(none.act?.subject?.drawn, "No message")
        XCTAssertEqual(none.act?.subject?.isMissing, true)
        // A subject with the same words has quotes.
        XCTAssertEqual(card(checks.git(checks.commit("No message"))).act?.subject?.drawn, "“No message”")
        XCTAssertEqual(card(checks.git(checks.commit("a b\n\n\(String(repeating: " ", count: 9))x   y\tz\n"))).message, ["    x y z"])
    }

    func testRefusedCards() {
        let early = card(checks.login { $0.binds = [] }, .ready, .mac)
        XCTAssertEqual(early.act?.lines, ["Log in to a server"])
        XCTAssertEqual(early.notices.map(\.fact), ["Refused: the login does not say which server it is for"])
        XCTAssertNil(early.reason)
        XCTAssertTrue(early.hasDetails)
        XCTAssertEqual(early.claims.map(\.label), ["Agent"])
        XCTAssertNil(card(checks.git(Data("hi".utf8))).act)
        // The content that was on the screen stays, with the reason over it.
        let changed = card(checks.login(), .changed) { $0.choices.showDetails = true }
        XCTAssertEqual(changed.act?.lines.first, "Log in to an unknown host")
        XCTAssertEqual(changed.notices.map(\.fact), ["Refused: the request changed"])
        XCTAssertEqual(changed.reason?.value.whole, "The relay changed this request")
        XCTAssertEqual(changed.footer.buttons.map(\.action), [.deny])
        XCTAssertNil(changed.trustLink)
        // The desk card waits for the owner too, and both keys deny.
        let desk = card(checks.git(Data("hi".utf8)), .refused, .mac) { $0.hasKeyboard = true }
        XCTAssertEqual(desk.footer.buttons.map(\.action), [.deny])
        XCTAssertEqual(desk.footer.returnKey, .deny)
        XCTAssertEqual(desk.footer.buttons.map(\.keys), [[.esc, .enter]])
    }

    /// A label has room for 11 characters. A monospaced value has its label above it.
    func testLabelsFit() {
        for v in Self.reviews(checks) {
            let m = card(v, .ready, .mac) { $0.choices.showDetails = true }
            for r in m.checked + m.grants.flatMap(\.rows) where !r.mono { XCTAssertLessThanOrEqual(r.label.count, 11, r.label) }
            for r in m.claims { XCTAssertLessThanOrEqual(r.label.count, 11, r.label) }
        }
    }

    func testDetailsShowEverythingThatIsHidden() {
        for v in Self.reviews(checks) {
            let closed = card(v), open = card(v) { $0.choices.showDetails = true }
            let differs = closed.checked != open.checked || closed.claims != open.claims || closed.reason != open.reason
            if differs { XCTAssertTrue(closed.hasDetails, v.title) }
            XCTAssertEqual(closed.hasDetails, open.hasDetails, "the link must stay: \(v.title)")
            XCTAssertEqual(closed.notices, open.notices)
        }
    }

    // MARK: Phases

    /// A text says what to do with a button that is there.
    func testEachTroubleNamesItsButton() {
        let v = checks.login(pins: [fp: "web-01"])
        let all: [SignTrouble] = [.lockout, .notSetUp, .keyDead, .keyMissing("git"), .macUnavailable, .noTouch, .agentUnreachable, .agentFailed("x"),
                                  .noLibrary(path: "/x"), .notAccepted, .relayRenamed(to: "b"), .clockAhead, .other("x")]
        for w in [DeviceWords.iPhone, .mac] {
            for t in all {
                let m = card(v, .signFailed(t), w), text = m.footer.result?.words.sentence ?? "", actions = m.footer.buttons.map(\.action)
                XCTAssertEqual(actions.first, .deny)
                if text.contains("ry again") { XCTAssertTrue(actions.contains(.tryAgain), "\(t)") }
                if text.contains("System Settings") { XCTAssertTrue(actions.contains(.openSettings), "\(t)") }
                if w.isMac { XCTAssertFalse(text.contains("passcode"), text) }
            }
        }
        XCTAssertEqual(card(v, .signFailed(.notSetUp), .mac).footer.buttons.last?.text, "Open System Settings")
        XCTAssertEqual(card(v, .signFailed(.notSetUp)).footer.buttons.last?.action, .tryAgain, "an iPhone app cannot open that page")
    }

    func testFooters() {
        let v = checks.login(pins: [fp: "web-01"])
        func words(_ p: RequestPhase, _ w: DeviceWords = .iPhone, _ v: Review? = nil, change: (inout CardState) -> Void = { _ in }) -> [String?] {
            let t = card(v ?? checks.login(pins: [fp: "web-01"]), p, w, change: change).footer.result!.words
            return [t.fact, t.sentence]
        }
        XCTAssertEqual(words(.loading), ["Getting the request from build-vm", nil])
        XCTAssertEqual(words(.loadFailed(.noAnswer(after: 5))), ["Cannot reach build-vm", "No answer in 5 seconds. The request can still be open."])
        XCTAssertEqual(words(.waitingForOwner(.biometry)), ["Look at the iPhone", "Face ID signs this login. 48 s left"])
        XCTAssertEqual(words(.waitingForOwner(.biometry), .mac), ["Use Touch ID", "48 s left"])
        XCTAssertEqual(words(.approved), ["Approved", nil])
        XCTAssertEqual(words(.approved, .iPhone, checks.git(checks.commit())), ["Approved", "The commit is signed."])
        XCTAssertEqual(words(.approved, .iPhone, checks.cert()) { $0.accessUntil = Date(timeIntervalSince1970: 900) },
                       ["Approved", "New logins until 00:15."])
        XCTAssertEqual(words(.approved, .mac, checks.cert("yk-ca")) { $0.accessUntil = Date(timeIntervalSince1970: 900) },
                       ["Approved", "New logins until 00:15."])
        XCTAssertEqual(words(.tooLate(by: "mac-desk")), ["Too late: approved on mac-desk", "The signature was already sent."])
        XCTAssertEqual(words(.elsewhere(.deny, on: "mac\u{202E}")), ["Denied on another device", nil])
        XCTAssertEqual(words(.elsewhere(.deny, on: "Ada’s Mac mini")), ["Denied on Ada’s Mac mini", nil])
        XCTAssertEqual(words(.elsewhere(.deny, on: "this Mac and it is safe")), ["Denied on another device", nil])
        XCTAssertEqual(words(.timeUp(gaveUp: false)), ["The time is over", "Asking build-vm how it ended."])
        XCTAssertEqual(words(.notConfirmed(timeOver: true)), ["Signed, but not confirmed", "The time is over. The signature may have been used."])
        XCTAssertEqual(words(.denyNotSent, .iPhone, checks.login { $0.others = ["mac-desk"] }),
                       ["Your Deny did not reach build-vm", "The request can still be open on mac-desk. 48 s left"])
        XCTAssertEqual(words(.pin(.wrong), .mac), ["That PIN did not work", "1 try left here. The YubiKey locks after 3 wrong PINs."])
        XCTAssertNil(card(v, .approved).footer.time)
        XCTAssertEqual(card(v, .denied).footer.closesAfter, 4)
        XCTAssertEqual(card(v, .denied, .mac).footer.closesAfter, 1.2)
        XCTAssertNil(card(v, .denied) { $0.voiceOver = true }.footer.closesAfter)
        XCTAssertEqual(card(v, .denied) { $0.voiceOver = true }.footer.buttons.map(\.action), [.close])
        XCTAssertEqual(card(nil, .notPaired).act?.lines, ["Not from a paired relay"])
        XCTAssertNil(card(nil, .notPaired).header.relay)
    }

    /// "Nothing was signed" needs the relay's word, and no signature sent from here. Green needs an
    /// approval that the relay confirmed.
    func testOnlyTheRelayMakesAnEnd() {
        for v in Self.reviews(checks) {
            for p in CardTextTests.phases {
                let r = card(v, p).footer.result
                let says = [r?.words.fact, r?.words.sentence].compactMap { $0 }.joined(separator: " ").contains("Nothing was signed")
                XCTAssertEqual(says, p == .denied || p == .expired, "\(p)")
                XCTAssertEqual(r?.words.tone == .ok, p == .approved, "\(p)")
            }
        }
    }

    func testTheRelaySaysHowARequestEnds() {
        func end(_ state: String, _ result: String? = nil, _ sent: RequestPhase.Answer? = nil) -> RequestPhase? {
            var r = core.request(key: "git", data: Data(), publicKey: Data(), state: state)
            r.result = result
            return RequestPhase(endOf: r, sent: sent)
        }
        XCTAssertNil(end("pending"))
        XCTAssertEqual(end("approved", nil, .approve), .approved)
        XCTAssertEqual(end("approved", nil, .deny), .tooLate(by: nil))
        XCTAssertEqual(end("approved"), .elsewhere(.approve, on: nil))
        XCTAssertEqual(end("denied", "denied on iphone", .deny), .denied)
        XCTAssertEqual(end("denied", nil, .approve), .elsewhere(.deny, on: nil))
        XCTAssertEqual(end("failed", "approved on mac-desk", .deny), .tooLate(by: "mac-desk"))
        XCTAssertEqual(end("failed", "approved on mac-desk", .approve), .elsewhere(.approve, on: "mac-desk"))
        XCTAssertEqual(end("failed", "denied on mac-desk"), .elsewhere(.deny, on: "mac-desk"))
        XCTAssertEqual(end("failed", "approved on  "), .elsewhere(.approve, on: "another device"))
        XCTAssertEqual(end("expired", "no answer in time"), .expired)
        XCTAssertEqual(end("expired", nil, .approve), .notConfirmed(timeOver: true))
        XCTAssertEqual(end("failed", "client went away"), .ended(.clientLeft))
        XCTAssertEqual(end("failed", "unpaired"), .ended(.deviceRemoved))
        XCTAssertEqual(end("failed", "new reason"), .ended(.other(Claim("new reason"))))
        XCTAssertEqual(end("new", nil), .ended(.other(Claim("new "))))
    }

    func testTheEndHasNoSwitchAndNoTimes() {
        for p in CardTextTests.phases where p.isEnd {
            XCTAssertTrue(card(checks.login(), p).notices.allSatisfy { $0.toggle == nil }, "\(p)")
            let m = card(checks.cert(), p)
            XCTAssertTrue(m.times.isEmpty && m.grants.isEmpty && m.sessionsLine == nil, "\(p)")
        }
        // The history still says where.
        let e = HistoryEntry(date: Date(), checks.cert(), request: core.request(key: "ssh-ca", data: Data(), publicKey: Data()), relay: core.relay, result: .approved,
                             asked: Date(), granted: 900, words: .iPhone, state: state(.approved))
        guard case .request(let q) = e.content else { return XCTFail("no request") }
        XCTAssertTrue(q.checked.contains { $0.label == "Where" })
    }

    /// A name over 200 characters is like a long subject: a notice, and no Approve before it was opened.
    func testALongNameMustBeOpened() {
        let edge = String(repeating: "n", count: 194), who = " <a@x> 1 +0000"
        XCTAssertEqual(card(checks.git(checks.commit(author: edge + who))).level, .routine)
        let long = "\(edge)n\(who)", tag = "object \(checks.objectID)\ntype commit\ntag v1\ntagger \(long)\n\nx\n"
        for (v, label) in [(checks.git(checks.commit(author: long)), "Author"), (checks.git(tag), "Tagger"),
                           (checks.git(checks.commit(author: "Ada" + who, committer: long)), "Committer")] {
            let m = card(v)
            XCTAssertTrue(m.notices.map(\.fact).contains("Long \(label.lowercased()) name: 201 characters"), "\(m.notices)")
            XCTAssertEqual(m.approve?.isReady, false)
            XCTAssertEqual(m.footer.right, "Read the \(label.lowercased()) name first")
            XCTAssertEqual(card(v) { $0.choices.opened.insert(.checked(label)) }.approve?.isReady, true)
            XCTAssertEqual(card(v) { $0.choices.showDetails = true }.approve?.isReady, true)
        }
    }

    /// The times of an SSH access, and that a session can stay open, must be seen before Approve.
    func testTheTimesMustBeSeen() {
        let m = card(checks.cert()) { $0.choices.warningsSeen = false }
        XCTAssertEqual(m.approve?.isReady, false)
        XCTAssertEqual(m.footer.right, "Scroll to see all")
        XCTAssertEqual(card(checks.cert()) { $0.choices.warningsSeen = false; $0.choices.pick(28800) }.footer.right, "Read the warning first")
    }

    func testPilesOfAccents() {
        let four = "a\u{300}\u{301}\u{323}\u{324}", pile = four + String(repeating: "\u{304}", count: 50)
        XCTAssertEqual(ShownText.oneLine(four), four)
        XCTAssertEqual(ShownText.oneLine(pile + "b"), four + "\u{FFFD}b")
        XCTAssertEqual(ShownText.clean(pile), four + "\u{FFFD}")
        for text in ["Tiếng Việt", "שָׁלוֹם", "ที่นี่", "नमस्ते", "\u{26A0}\u{FE0F}", "👩‍🔬"] { XCTAssertEqual(ShownText.withoutPiles(text).text, text) }
        let m = card(checks.git(checks.commit("Fix \(pile)\n")))
        XCTAssertEqual(m.notices.map(\.fact), ["Hidden characters in the message"])
        XCTAssertEqual(m.act?.subject?.drawn, "“Fix \(four)\u{FFFD}”")
    }

    // MARK: The desk

    func testDeskKeys() {
        let plain = checks.login(pins: [fp: "web-01"]), danger = checks.login(), refused = checks.login { $0.binds = [] }
        let click: (inout CardState) -> Void = { $0.hasKeyboard = true }
        func keys(_ m: CardModel) -> [[CardModel.Button.Key]] { m.footer.buttons.map(\.keys) }
        // Only while the card has the keyboard.
        XCTAssertEqual(keys(card(plain, .ready, .mac)), [[], []])
        XCTAssertNil(card(plain, .ready, .mac).footer.returnKey)
        XCTAssertEqual(keys(card(plain, .ready, .mac, change: click)), [[.esc], [.enter]])
        XCTAssertEqual(card(plain, .ready, .mac, change: click).footer.returnKey, .approve)
        // The sign is there while the button waits, and Return does nothing yet.
        XCTAssertEqual(keys(card(plain, .notReady, .mac, change: click)), [[.esc], [.enter]])
        XCTAssertNil(card(plain, .notReady, .mac, change: click).footer.returnKey)
        XCTAssertEqual(card(plain, .notReady, .mac) { $0.typing = true; $0.waiting = 2 }.footer.right, "Stop typing to answer.")
        XCTAssertEqual(card(plain, .notReady, .mac).footer.buttons.map(\.isReady), [false, false])
        XCTAssertEqual(card(plain, .notReady).footer.buttons.map(\.isReady), [true, false], "Deny works at once on the iPhone")
        // Return never approves a card with a switch, also when every switch is on.
        let on = card(danger, .ready, .mac) { $0.hasKeyboard = true; $0.choices.set(.unknownHost, true) }
        XCTAssertEqual(on.approve?.isReady, true)
        XCTAssertNil(on.footer.returnKey)
        XCTAssertEqual(keys(on), [[.esc], []])
        XCTAssertEqual(card(plain, .pin(.first), .mac, change: click).footer.returnKey, .unlock)
        XCTAssertEqual(keys(card(plain, .pin(.first), .mac, change: click)), [[.esc], [.enter]])
        XCTAssertEqual(card(plain, .pin(.blocked), .mac, change: click).footer.buttons.map(\.action), [.deny])
        XCTAssertEqual(keys(card(plain, .pin(.blocked), .mac, change: click)), [[.esc]])
        XCTAssertEqual(keys(card(refused, .ready, .mac, change: click)), [[.esc, .enter]])
        XCTAssertEqual(card(refused, .ready, .mac, change: click).footer.returnKey, .deny)
        XCTAssertEqual(keys(card(plain, change: click)), [[], []], "an iPhone has none")
        XCTAssertEqual(CardText.keyHint([.esc, .enter]), "Press Escape or Return.")
        XCTAssertEqual(CardText.keyHint([]), "")
    }

    // MARK: Time and memory

    func testTimeLeft() {
        var r = core.request(key: "git", data: Data(), publicKey: Data()) // from 900 to 2000
        let t = { Date(timeIntervalSince1970: $0) }
        XCTAssertEqual(TimeLeft.sinceFirstSeen(r, first: t(0), now: t(10), limit: 300), 290)
        XCTAssertEqual(TimeLeft.sinceFirstSeen(r, first: t(0), now: t(299.5), limit: 300), 1)
        XCTAssertEqual(TimeLeft.sinceFirstSeen(r, first: t(0), now: t(301), limit: 300), 0)
        XCTAssertEqual(TimeLeft.sinceFirstSeen(r, first: t(50), now: t(0), limit: 300), 300, "a clock that was set back")
        XCTAssertEqual(TimeLeft.untilExpiry(r, now: t(1990), clockAhead: 0), 10)
        XCTAssertEqual(TimeLeft.untilExpiry(r, now: t(2050), clockAhead: 60), 10)
        XCTAssertEqual(TimeLeft.untilExpiry(r, now: t(0), clockAhead: 0), 1100, "never more than the relay gives")
        r.created = .min
        r.expires = .max
        XCTAssertEqual(TimeLeft.untilExpiry(r, now: t(0), clockAhead: 0), 24 * 3600)
        r.created = .max
        r.expires = .min
        XCTAssertEqual(TimeLeft.untilExpiry(r, now: t(0), clockAhead: .nan), 0)
        XCTAssertEqual(TimeLeft.sinceFirstSeen(r, first: t(0), now: t(0), limit: 300), 0)
    }

    /// git writes a new date on each try, and that is still the same commit.
    func testRecentDenials() {
        var d = RecentDenials()
        let t = Date(timeIntervalSince1970: 10_000)
        d.add(checks.git(checks.commit("One\n", author: "Ada <a@x> 1 +0000")), at: t)
        d.add(checks.login(), at: t)
        let again = checks.git(checks.commit("One\n", author: "Ada <a@x> 99 +0000"))
        XCTAssertEqual(d.minutesAgo(again, now: t.addingTimeInterval(5)), 1)
        XCTAssertEqual(d.minutesAgo(again, now: t.addingTimeInterval(150)), 2)
        XCTAssertNil(d.minutesAgo(again, now: t.addingTimeInterval(601)))
        XCTAssertNil(d.minutesAgo(again, now: t.addingTimeInterval(-5)))
        XCTAssertNil(d.minutesAgo(checks.git(checks.commit("Two\n")), now: t))
        XCTAssertNil(d.minutesAgo(checks.login(user: "ops"), now: t))
        XCTAssertNil(d.minutesAgo(checks.cert(), now: t))
        let m = card(again) { $0.deniedMinutesAgo = 2 }
        XCTAssertEqual(m.level, .notice)
        XCTAssertEqual(m.notices.map(\.spoken), ["You denied a request like this 2 min ago. Same commit, from build-vm."])
    }

    func testManyRequests() {
        var c = RequestCount()
        let t = Date(timeIntervalSince1970: 0)
        let numbers = (1...5).map { c.number(rk: "a", id: "\($0)", now: t.addingTimeInterval(Double($0))) }
        XCTAssertEqual(numbers, [1, 2, 3, 4, 5])
        XCTAssertEqual(c.number(rk: "a", id: "4", now: t.addingTimeInterval(20)), 4, "asked again")
        XCTAssertEqual(c.number(rk: "b", id: "1", now: t), 1)
        XCTAssertEqual(c.number(rk: "a", id: "9", now: t.addingTimeInterval(600)), 1)
        let v = checks.login(pins: [fp: "web-01"])
        XCTAssertNil(card(v) { $0.requestNumber = 3 }.footer.right)
        XCTAssertEqual(card(v) { $0.requestNumber = 4 }.footer.right, "4th request from build-vm in 5 min")
        XCTAssertEqual(card(v) { $0.requestNumber = 4; $0.waiting = 1 }.footer.right, "1 more waiting")
    }

    // MARK: A changed request

    /// The relay may change the state and the result of a request on the screen, and nothing else.
    func testARefreshMayChangeOnlyTheState() {
        let r = core.request(key: "git", data: Data([1]), publicKey: Data([2]), payload: Data([3]), remote: "a")
        var later = r
        later.state = "failed"
        later.result = "approved on mac-desk"
        XCTAssertTrue(r.sameContent(as: later))
        let changes: [(String, (inout SignRequest) -> Void)] = [
            ("id", { $0.id = "x" }), ("relay", { $0.relay = "x" }), ("rk", { $0.rk = "x" }), ("created", { $0.created += 1 }),
            ("expires", { $0.expires += 1 }), ("key", { $0.key = "x" }), ("publicKey", { $0.publicKey = "x" }), ("data", { $0.data = "x" }),
            ("flags", { $0.flags = 7 }), ("caller", { $0.caller?.cwd = "x" }), ("binds", { $0.binds = nil }), ("payload", { $0.payload = "x" }),
            ("remote", { $0.remote = "b" }), ("device", { $0.device = "x" }), ("others", { $0.others = ["x"] }),
            ("objects", { $0.objects = "x" }),
        ]
        for (name, change) in changes {
            var b = later
            change(&b)
            XCTAssertFalse(r.sameContent(as: b), name)
        }
        // A new field must be in this list, or in the two that may change.
        XCTAssertEqual(Set(Mirror(reflecting: r).children.compactMap(\.label)), Set(changes.map(\.0)).union(["state", "result"]))
    }
}
