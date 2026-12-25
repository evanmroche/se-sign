#if os(macOS)
import AgentSignCore
import Foundation
import XCTest
@testable import agent_sign_desk

/// The rules, one step at a time. FleetStateTests runs whole updates.
final class FleetPlanTests: XCTestCase {
    typealias Plan = FleetPlan
    let old = String(repeating: "a", count: 40), new = String(repeating: "b", count: 40)
    var t: Plan.Target { .init(commit: new, release: "1.5.0") }
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var r = Plan.Rollout()
    var automatic = true, checked = true
    var running: Set<String> = []

    func update(_ state: String, mode: String = "on", target: String = "", error: String = "", checked: Int = 1) -> RelayStatus.Update {
        try! JSONDecoder().decode(RelayStatus.Update.self, from: JSONSerialization.data(withJSONObject:
            ["mode": mode, "state": state, "target": target, "error": error, "checked": checked] as [String: Any]))
    }

    func relay(_ standing: Plan.Standing = .behind, _ u: RelayStatus.Update? = nil, answer: Plan.Answer = .yes, id: String = "rk1", name: String = "vm") -> Plan.Seen {
        .init(id: id, name: name, kind: .relay, version: "1.4.0+\(old)", standing: standing, answer: answer, update: u ?? update("idle"))
    }

    func mac(_ standing: Plan.Standing = .behind, answer: Plan.Answer = .yes) -> Plan.Seen {
        .init(id: "rkm", name: "mac", kind: .macRelay, version: "1.4.0+\(old)", standing: standing, answer: answer)
    }

    func desk(_ standing: Plan.Standing = .behind, crashed: Bool = false) -> Plan.Seen {
        .init(id: Plan.deskID, name: "Agent Sign Desk", kind: .desk, version: "1.4.0+\(old)", standing: standing, crashed: crashed)
    }

    func phone(_ standing: Plan.Standing = .behind, version: String? = nil) -> Plan.Seen {
        .init(id: Plan.phoneID, name: "iPhone", kind: .phone, version: version ?? "1.4.0+\(old)", standing: standing)
    }

    @discardableResult
    func step(_ seen: Plan.Seen..., after: TimeInterval = 5, target: Plan.Target? = nil) -> [Plan.Action] {
        now += after
        return Plan.step(&r, target: target ?? t, seen: seen, automatic: automatic, checked: checked, running: running, now: now)
    }

    func apply(_ o: Plan.Outcome, _ a: Plan.Action, for target: Plan.Target? = nil) { Plan.apply(o, of: a, for: target ?? t, to: &r, now: now) }
    func part(_ id: String = "rk1") -> Plan.Part { r.parts.first { $0.id == id }! }
    func check(_ id: String, _ s: Plan.State, _ detail: String, _ next: String? = nil, line: UInt = #line) {
        let p = part(id)
        XCTAssertEqual(p.state, s, line: line)
        XCTAssertTrue(detail.isEmpty ? p.detail.isEmpty : p.detail.contains(detail), "\(p.detail)", line: line)
        if let next { XCTAssertTrue(p.next?.contains(next) == true, "\(p.next ?? "nil")", line: line) }
    }

    // MARK: Order

    func testNothingStartsWithoutACheckedRelease() {
        XCTAssertEqual(Plan.step(&r, target: nil, seen: [relay(), desk()], automatic: true, running: [], now: now), [])
        check("rk1", .waiting, "No checked release")
        XCTAssertEqual(Plan.overall(r, automatic: true).title, "Not checked yet")
        r.trouble = .checkFailed
        XCTAssertEqual(Plan.overall(r, automatic: true).title, "Could not check for updates")
    }

    func testRelaysGoTogetherThenTheMacThenTheDeskThenTheIPhone() {
        let second = relay(id: "rk2", name: "vm2")
        XCTAssertEqual(step(relay(), second, mac(), desk(), phone()), [.ask("rk1"), .ask("rk2")])
        check("rkm", .waiting, "Waits for the relays")
        check("desk", .waiting, "Waits for the relays")
        // One relay is done, and the other one still settles.
        step(relay(.current), relay(.current, id: "rk2"), mac(), desk(), phone())
        XCTAssertEqual(step(relay(.current), relay(.current, id: "rk2"), mac(), desk(), phone(), after: 30), [])
        XCTAssertEqual(step(relay(.current), relay(.current, id: "rk2"), mac(), desk(), phone(), after: 31), [.installMacRelay("rkm")])
        running = ["rkm"]
        XCTAssertEqual(step(relay(.current), mac(), desk(), phone()), [])
        running = []
        apply(.done, .installMacRelay("rkm"))
        check("rkm", .updating, "Waits for mac to answer")
        XCTAssertEqual(step(relay(.current), mac(.current), desk(), phone()), [])
        XCTAssertEqual(step(relay(.current), mac(.current), desk(), phone(), after: 60), [.installDesk])
        apply(.done, .installDesk)
        XCTAssertEqual(step(relay(.current), mac(.current), desk(), phone()), [])
        check("iphone", .waiting, "Waits for Agent Sign Desk")
        XCTAssertEqual(step(relay(.current), mac(.current), desk(.current), phone()), [.buildPhone])
        let b = Plan.Build(commit: new, path: "/x.app")
        apply(.built(b), .buildPhone)
        XCTAssertEqual(step(relay(.current), mac(.current), desk(.current), phone()), [.installPhone(b)])
        apply(.done, .installPhone(b))
        XCTAssertEqual(part("iphone").version, "1.5.0+\(new)")
        step(relay(.current), mac(.current), desk(.current), phone(.current))
        XCTAssertEqual(Plan.overall(r, automatic: true).title, "Everything is up to date (1.5.0)")
    }

    func testOnlyOneStepRunsOnThisMac() {
        running = ["iphone"]
        XCTAssertEqual(step(desk(), phone()), [])
        check("desk", .waiting, "another step on this Mac")
    }

    /// The desk waits for the first answer of each relay, and then stops only when all are away.
    func testNoRelayAnswersStopsTheDesk() {
        XCTAssertEqual(step(relay(answer: .none), desk(), phone()), [])
        check("desk", .waiting, "Waits for the relays")
        XCTAssertEqual(step(relay(answer: .away), relay(answer: .away, id: "rk2"), desk(), phone()), [])
        check("rk1", .waiting, "Cannot reach vm", "Start vm")
        check("desk", .waiting, "No relay answers")
        check("iphone", .waiting, "No relay answers")
        XCTAssertEqual(step(relay(answer: .away), relay(.current, id: "rk2"), desk(), phone()), [.installDesk], "one relay is enough")
        // A relay that answers with an error did not show that it works.
        r = .init()
        XCTAssertEqual(step(relay(answer: .error("x")), relay(answer: .away, id: "rk2"), desk(), phone()), [])
        check("desk", .waiting, "No relay answers")
        XCTAssertEqual(step(relay(answer: .error("x")), relay(.current, id: "rk2"), desk(), phone()), [.installDesk])
    }

    /// An old target can be from a key that the owner has revoked. Relays check that themselves.
    func testNothingStartsHereBeforeAGoodCheck() {
        checked = false
        XCTAssertEqual(step(relay(), mac(), desk(), phone()), [.ask("rk1")])
        r = .init()
        XCTAssertEqual(step(mac(), desk(), phone()), [])
        for id in ["rkm", "desk", "iphone"] { check(id, .waiting, "Waits for a good check") }
        checked = true
        XCTAssertEqual(step(mac(), desk(), phone()), [.installMacRelay("rkm")])
    }

    /// A step that is put off for a moment keeps its place in the order, but not for ever.
    func testAStepThatWaitsHoldsUpTheNext() {
        for (seen, a, next, detail) in [([mac(), desk()], Plan.Action.installMacRelay("rkm"), Plan.Action.installDesk, "Waits for the relays"),
                                        ([desk(), phone()], .installDesk, .buildPhone, "Waits for Agent Sign Desk")] {
            r = .init()
            func go(_ after: TimeInterval) -> [Plan.Action] {
                now += after
                return Plan.step(&r, target: t, seen: seen, automatic: true, running: [], now: now)
            }
            XCTAssertEqual(go(5), [a])
            for _ in 0..<9 {
                apply(.waiting("Waits for an open request"), a)
                XCTAssertEqual(go(5), [])
                check(next.part, .waiting, detail)
                XCTAssertEqual(go(295), [a])
            }
            apply(.waiting("Waits for an open request"), a)
            XCTAssertEqual(go(5), [next], "after 45 minutes")
        }
        // A part that needs a person does not hold up the others.
        r = .init()
        step(mac(), desk())
        apply(.waiting("x"), .installMacRelay("rkm"))
        XCTAssertEqual(step(mac(), desk(), after: 300), [.installMacRelay("rkm")])
        apply(.needsYou("a", next: "b", .noGo), .installMacRelay("rkm"))
        XCTAssertEqual(step(mac(), desk()), [.installDesk])
    }

    func testADeskWithNoRelaysUpdatesItself() { XCTAssertEqual(step(desk()), [.installDesk]) }

    // MARK: A Linux relay

    func testRelayStates() {
        step(relay())
        check("rk1", .updating, "Asked to check")
        for (state, want) in [("checking", "Checking"), ("building", "Building"), ("installing", "Installing")] {
            step(relay(.behind, update(state)))
            check("rk1", .updating, want)
        }
        step(relay(.behind, update("waiting")))
        check("rk1", .waiting, "when no request is open")
        step(relay(answer: .away))
        check("rk1", .updating, "Waits for vm to answer again")
        step(relay(.current))
        check("rk1", .updating, "Checking that it stays up")
        // It goes away again: the time starts again.
        step(relay(answer: .away), after: 50)
        step(relay(.current), after: 50)
        check("rk1", .updating, "Checking that it stays up")
        step(relay(.current), after: 60)
        check("rk1", .current, "")
        step(relay(.current, answer: .away))
        check("rk1", .current, "Cannot reach it now")
    }

    func testUpdatesOffShowsTheCommand() {
        XCTAssertEqual(step(relay(.behind, update("idle", mode: "off")), desk()), [.installDesk], "it does not stop the others")
        check("rk1", .needsYou, "Updates are off on vm", "sudo agent-sign-update enable \(new)")
        // Updates can be on there: the same command would pin the keys again for nothing.
        step(relay(.behind, update("idle", mode: "off", error: "the relay cannot read the state of the updater")))
        check("rk1", .needsYou, "cannot read the state of its updater", "On vm, run: sudo agent-sign-update now")
        XCTAssertEqual(part().reason, .unreadable)
        var s = relay()
        s.update = nil
        step(s)
        check("rk1", .needsYou, "Updates are off")
        step(relay(.behind, update("idle", mode: "local")))
        check("rk1", .waiting, "The desk on that Mac", "agent-sign-desk local vm")
    }

    /// What relay/deploy/agent-sign-update writes for a release that it skips from then on.
    var skipped: String { "the relay at \(new) did not stay up. Rolled back. \(new) is skipped until a newer release." }

    func testRolledBackRelayIsNotAskedAgain() {
        step(relay())
        let u = update("failed", target: new, error: skipped, checked: 2)
        step(relay(.behind, u))
        check("rk1", .failed, "vm did not keep the update: the relay at 1.5.0 did not stay up. Rolled back. 1.5.0 is skipped until a newer release",
              "sudo agent-sign-update enable \(new)")
        XCTAssertFalse(Plan.words(part()).contains(".."))
        XCTAssertEqual(part().reason, .wentBack)
        XCTAssertNil(part().nextTry)
        XCTAssertEqual(step(relay(.behind, u), after: 86400), [])
        XCTAssertEqual(part().failures, 1, "the same failure counts once")
        // The updater looks at it again at each check, and that is no news.
        step(relay(.behind, update("checking", checked: 2)))
        check("rk1", .failed, "did not keep")
        // The owner says so. The old answer is no news at first.
        XCTAssertTrue(Plan.retry("VM", in: &r))
        XCTAssertEqual(step(relay(.behind, u)), [.ask("rk1")])
        XCTAssertEqual(step(relay(.behind, u)), [])
        check("rk1", .updating, "Asked")
        // The relay starts its updater at most once in 10 minutes, so the old answer stays old.
        XCTAssertEqual(step(relay(.behind, u), after: 640), [])
        check("rk1", .updating, "Asked")
        XCTAssertEqual(step(relay(.behind, u), after: 15), [.ask("rk1")])
        step(relay(.behind, update("failed", target: new, error: skipped, checked: 3)))
        check("rk1", .failed, "did not keep")
        // Root on the server allowed it again, and its updater works.
        for (state, want) in [("building", "Building"), ("installing", "Installing")] {
            step(relay(.behind, update(state, target: new, checked: 3)))
            check("rk1", .updating, want)
        }
        step(relay(.behind, update("failed", target: new, error: skipped, checked: 4)))
        check("rk1", .failed, "did not keep")
        XCTAssertEqual(step(relay(.behind, update("idle", checked: 2))), [.ask("rk1")])
        step(relay(.behind, u))
        check("rk1", .failed, "did not keep")
        automatic = false
        XCTAssertEqual(step(relay(.behind, update("idle", checked: 2))), [])
        check("rk1", .needsYou, "is available")
        automatic = true
        // A newer release starts again.
        XCTAssertEqual(step(relay(.behind, u), target: .init(commit: String(repeating: "c", count: 40), release: "1.6.0")), [.ask("rk1")])
    }

    /// The updater skips or refuses these at each check. The words are in relay/deploy/agent-sign-update.
    func testOnlyASkippedReleaseStops() {
        for (text, want) in [(skipped, "1.5.0 is skipped"), ("skip \(new): it failed before, or you rolled it back", "you rolled it back"),
                             ("skip \(new): you rolled it back", "you rolled it back"),
                             ("refuse \(new): the installed commit \(old) is not in main of the source", "the installed commit aaaaaaa is not in main")] {
            r = .init()
            step(relay(.behind, update("failed", target: new, error: text)))
            check("rk1", .failed, want, "sudo agent-sign-update enable \(new)")
            XCTAssertNil(part().nextTry)
        }
        for (text, want) in [("could not get the Go toolchain or the modules for \(new). The next check tries again.", "could not get the Go toolchain or the modules for 1.5.0"),
                             ("the build of \(new) failed.", "the build of 1.5.0 failed"), ("could not write the files of \(new). Nothing changed.", "could not write the files of 1.5.0. Nothing changed"),
                             ("the install of \(new) was interrupted. The next check tries again.", "the install of 1.5.0 was interrupted"),
                             ("skip \(new) for now: its build failed 3 times. The next try is after one day.", "skip 1.5.0 for now: its build failed 3 times. The next try is after one day"),
                             ("the relay at \(new) did not stay up. It was down before too. Rolled back.", "the relay at 1.5.0 did not stay up. It was down before too. Rolled back")] {
            r = .init()
            step(relay())
            let u = update("failed", target: new, error: text, checked: 2)
            step(relay(.behind, u))
            XCTAssertEqual(part().detail, "The update on vm failed: \(want)")
            XCTAssertNil(part().next)
            XCTAssertEqual(part().nextTry, now + 300)
            Plan.updateAll(&r)
            XCTAssertEqual(step(relay(.behind, u)), [.ask("rk1")], "Update everything tries it")
        }
        // The relay's own timer: the desk waits after that failure too.
        r = .init()
        step(relay(.behind, update("building", target: new)))
        XCTAssertEqual(step(relay(.behind, update("failed", target: new, error: "the build of \(new) failed.", checked: 2))), [])
        check("rk1", .failed, "the build of 1.5.0 failed")
    }

    /// The desk knows a release that the updater skips only by these words.
    func testTheWordsOfTheUpdater() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../..").standardizedFileURL
        guard let text = try? String(contentsOf: root.appendingPathComponent("relay/deploy/agent-sign-update"), encoding: .utf8) else { throw XCTSkip("not in a checkout") }
        for words in ["$commit is skipped until a newer release.", "skip $newest: it failed before", "skip $base: you rolled it back", "die \"refuse $newest: ", "did not stay up."] {
            XCTAssertTrue(text.contains(words), words)
        }
    }

    /// The updater waited 30 minutes for the end of the requests, and ended. Nothing runs there.
    func testABusyRelayIsAskedAgain() {
        step(relay())
        step(relay(.behind, update("waiting", target: new)), after: 1800)
        check("rk1", .waiting, "when no request is open")
        let u = update("waiting", target: new, error: "\(new) waits: the relay was busy (pending 1). The next check tries again.", checked: 2)
        step(relay(.behind, u))
        check("rk1", .failed, "vm was busy with requests")
        XCTAssertEqual(step(relay(.behind, u), after: 299), [])
        XCTAssertEqual(step(relay(.behind, u), after: 1), [.ask("rk1")])
        // Another desk process sees only the end.
        r = .init()
        XCTAssertEqual(step(relay(.behind, u)), [.ask("rk1")])
        automatic = false
        r = .init()
        XCTAssertEqual(step(relay(.behind, u)), [])
        check("rk1", .needsYou, "is available")
    }

    func testARelayWithAnUnknownCommitIsNoFailure() {
        var s = relay(.unknown)
        s.looking = true
        for auto in [true, false] {
            automatic = auto
            XCTAssertEqual(step(s, after: 3600), [])
            check("rk1", .waiting, "Checking for a newer release")
        }
        // It installed the newer release after the desk asked for the older one.
        automatic = true
        r = .init()
        step(relay())
        XCTAssertEqual(step(s, after: 130), [])
        check("rk1", .waiting, "Checking for a newer release")
        XCTAssertEqual(step(s, desk()), [.installDesk], "it does not hold up the others")
        // The desk looked, and still does not know the commit.
        s.looking = false
        XCTAssertEqual(step(s), [.ask("rk1")])
        // Its updater works: that says more.
        s.looking = true
        s.update = update("building")
        step(s)
        check("rk1", .updating, "Building")
    }

    func testRelayFailuresTryAgainLater() {
        for (u, want) in [(update("failed", error: "git fetch failed", checked: 2), "git fetch failed"), (update("failed", checked: 2), "The check on vm failed"),
                          (update("not_release", checked: 2), "not a release"), (update("idle", checked: 2), "found no newer release")] {
            r = .init()
            step(relay())
            step(relay(.behind, u), after: 121)
            check("rk1", .failed, want)
            XCTAssertEqual(part().nextTry, now + 300)
            XCTAssertEqual(step(relay(.behind, u), after: 299), [])
            step(relay(answer: .away), after: 0)
            check("rk1", .failed, want)
            XCTAssertEqual(step(relay(.behind, u), after: 1), [.ask("rk1")])
        }
        // An answer from before the question means nothing until the relay may start its updater again.
        r = .init()
        step(relay())
        XCTAssertEqual(step(relay(), after: 300), [])
        XCTAssertEqual(step(relay(), after: 361), [.ask("rk1")])
        step(relay(), after: 2700 - 661)
        XCTAssertEqual(step(relay(), after: 1), [])
        check("rk1", .failed, "did not start the update in 45 minutes")
    }

    func testRelayTimeouts() {
        for (s, want) in [(relay(.behind, update("building")), "did not finish"), (relay(.behind, update("waiting")), "A request stayed open"),
                          (relay(answer: .away), "did not come back"), (relay(answer: .error("x")), "did not come back")] {
            r = .init()
            step(relay())
            step(s, after: 2700)
            XCTAssertNotEqual(part().state, .failed)
            step(s, after: 1)
            check("rk1", .failed, want)
            XCTAssertNotNil(part().next)
            // The relay still says the same a day later.
            for _ in 0..<288 {
                XCTAssertEqual(step(s, desk(.current), after: 300), [])
                check("rk1", .failed, want)
            }
            XCTAssertEqual(part().failures, 1)
        }
        // It goes on after all. The others do not wait for its later tries.
        r = .init()
        step(relay(.behind, update("building")), desk())
        XCTAssertEqual(step(relay(.behind, update("building")), desk(), after: 2701), [.installDesk])
        apply(.failed("x", next: nil), .installDesk)
        XCTAssertEqual(step(relay(.behind, update("installing")), desk(), after: 300), [.installDesk])
        check("rk1", .updating, "Installing")
        // The owner starts it again, so the others wait again.
        r = .init()
        step(relay(.behind, update("building")))
        step(relay(.behind, update("building")), after: 2701)
        XCTAssertTrue(Plan.retry("vm", in: &r))
        XCTAssertEqual(step(relay(.behind, update("building")), desk()), [.ask("rk1")])
    }

    /// The relay's own timer started an update of an older release. The desk asks after it.
    func testRelayThatWorkedByItselfIsAsked() {
        automatic = false
        XCTAssertEqual(step(relay(.behind, update("building", target: old))), [])
        check("rk1", .updating, "Building")
        XCTAssertEqual(step(relay()), [])
        check("rk1", .needsYou, "1.5.0 is available", "Update everything")
        automatic = true
        step(relay(.behind, update("building", target: old)))
        XCTAssertEqual(step(relay()), [.ask("rk1")])
    }

    func testRelayErrorNamesTheRelay() {
        step(relay(answer: .error("unknown device")))
        check("rk1", .needsYou, "vm answered with an error: unknown device", "pair this Mac")
    }

    func testAskOutcomes() {
        step(relay())
        let p = part()
        apply(.done, .ask("rk1"))
        XCTAssertEqual(part(), p)
        // The answer was lost, and the relay can build already.
        apply(.waiting("The relay did not answer"), .ask("rk1"))
        check("rk1", .updating, "did not answer")
        XCTAssertEqual(step(relay(), desk(), after: 659), [])
        check("desk", .waiting, "Waits for the relays")
        XCTAssertEqual(step(relay(), after: 1), [.ask("rk1")])
        apply(.failed("updates are off", next: nil), .ask("rk1"))
        check("rk1", .failed, "updates are off")
        apply(.failed("x", next: nil), .ask("gone"))
    }

    // MARK: This Mac

    func testMacRelay() {
        step(mac(answer: .none))
        XCTAssertEqual(part("rkm").detail, "")
        step(mac(answer: .away))
        check("rkm", .waiting, "Cannot reach mac", "Start the relay")
        step(mac(.current, answer: .none))
        step(mac(.current, answer: .away))
        check("rkm", .current, "Cannot reach it now")
        XCTAssertEqual(step(mac()), [.installMacRelay("rkm")])
        apply(.done, .installMacRelay("rkm"))
        step(mac(.current, answer: .away))
        check("rkm", .updating, "answer again")
        step(mac(answer: .away), after: 301)
        check("rkm", .failed, "does not answer with the new version", "agent-sign.log")
        XCTAssertEqual(step(mac(), after: 86400), [], "not again by itself")
        check("rkm", .failed, "does not answer with the new version")
        r = .init()
        XCTAssertEqual(step(mac(.unknown), after: 400), [])
        check("rkm", .needsYou, "development build", "Try again")
        XCTAssertTrue(Plan.retry("rkm", in: &r))
        XCTAssertEqual(step(mac(.unknown)), [.installMacRelay("rkm")])
    }

    /// The script of the desk before the restart can still run, so nothing starts before the relay answers.
    func testMacRelayAfterARestart() {
        XCTAssertEqual(step(mac()), [.installMacRelay("rkm")])
        XCTAssertEqual(step(mac(answer: .none), desk()), [])
        check("desk", .waiting, "Waits for the relays")
        XCTAssertEqual(step(mac(.current), desk()), [])
        check("rkm", .updating, "Checking that it stays up")
        XCTAssertEqual(step(mac(.current), desk(), after: 60), [.installDesk])
    }

    func testAStoppedStepWaitsForTheOwner() {
        for state in [Plan.State.failed, .needsYou] {
            r = .init()
            automatic = true
            step(mac())
            apply(.stopped(state, "It did not work", next: "Choose Try again", .wentBack), .installMacRelay("rkm"))
            for answer in [Plan.Answer.yes, .away] {
                XCTAssertEqual(step(mac(answer: answer), after: 86400), [])
                check("rkm", state, "It did not work", "Try again")
            }
            XCTAssertEqual(step(mac(), desk()), [.installDesk], "it does not stop the others")
            Plan.updateAll(&r)
            XCTAssertEqual(step(mac()), [], "Update everything leaves it out")
            check("rkm", state, "It did not work", "Try again")
            XCTAssertTrue(Plan.retry("mac", in: &r))
            XCTAssertEqual(step(mac()), [.installMacRelay("rkm")])
        }
    }

    func testDeskThatDoesNotRestartFails() {
        step(desk())
        apply(.done, .installDesk)
        step(desk(), after: 300)
        check("desk", .updating, "Restarting")
        step(desk(), after: 1)
        check("desk", .failed, "did not restart", "Quit and open")
    }

    /// The desk stopped in the middle of its own build: one new try at once, then with waits.
    func testStepThatStopsInTheMiddle() {
        XCTAssertEqual(step(desk()), [.installDesk])
        XCTAssertEqual(step(desk()), [.installDesk])
        XCTAssertEqual(step(desk()), [])
        check("desk", .failed, "stopped during this step, 2 times")
        XCTAssertEqual(step(desk(), after: 299), [])
        XCTAssertEqual(step(desk(), after: 1), [.installDesk])
    }

    func testCrashedVersionIsNotInstalledAgain() {
        XCTAssertEqual(step(desk(crashed: true)), [])
        check("desk", .failed, "crashed at launch", "Try again")
        XCTAssertEqual(step(desk(crashed: true), after: 86400), [])
        XCTAssertTrue(Plan.retry("desk", in: &r))
        XCTAssertEqual(step(desk(crashed: true)), [.installDesk])
    }

    func testOutcomesOfAStep() {
        step(desk())
        apply(.waiting("Installs when the approval card closes"), .installDesk)
        check("desk", .waiting, "approval card")
        XCTAssertEqual(step(desk(), after: 299), [])
        XCTAssertEqual(step(desk(), after: 1), [.installDesk])
        apply(.needsYou("a", next: "b", .noGo), .installDesk)
        check("desk", .needsYou, "a", "b")
        step(desk(), after: 300)
        apply(.failed("line 1\nthe reason\u{1b}\n", next: "c"), .installDesk)
        XCTAssertEqual(part("desk").detail, "the reason")
        XCTAssertEqual(part("desk").nextTry, now + 300)
        step(desk(), after: 300)
        apply(.failed("again", next: nil), .installDesk)
        XCTAssertEqual(part("desk").nextTry, now + 600)
    }

    func testClockThatWasWrong() {
        step(desk())
        apply(.waiting("x"), .installDesk)
        now -= 86400
        XCTAssertEqual(step(desk()), [.installDesk])
    }

    // MARK: The owner

    func testAutomaticOff() {
        automatic = false
        XCTAssertEqual(step(relay(), mac(), desk(), phone()), [])
        for id in ["rk1", "rkm", "desk", "iphone"] { check(id, .needsYou, "1.5.0 is available", "Update everything") }
        XCTAssertEqual(Plan.overall(r, automatic: false).title, "Update 1.5.0 is available")
        Plan.updateAll(&r)
        XCTAssertEqual(step(relay(), mac(), desk(), phone()), [.ask("rk1")])
        XCTAssertEqual(Plan.overall(r, automatic: false).title, "Update 1.5.0: 0 of 4 done")
        XCTAssertTrue(r.owner)
        step(relay(.current), desk(.current))
        step(relay(.current), desk(.current), after: 60)
        XCTAssertFalse(r.owner, "the next release waits for the owner again")
    }

    /// Retry of one part starts only that part, and its failure stays on the screen.
    func testRetryWithAutomaticOff() {
        automatic = false
        step(desk(), phone())
        XCTAssertTrue(Plan.retry("iphone", in: &r))
        XCTAssertEqual(step(desk(), phone()), [.buildPhone])
        apply(.failed("no space", next: nil), .buildPhone)
        XCTAssertEqual(step(desk(), phone(), after: 86400), [])
        check("iphone", .failed, "no space")
        XCTAssertNil(part("iphone").nextTry)
        XCTAssertFalse(Plan.retry("nothing", in: &r))
        Plan.updateAll(&r)
        XCTAssertEqual(step(desk(.current), phone()), [.buildPhone])
        // It runs: a second click changes nothing.
        let before = r.parts
        XCTAssertTrue(Plan.retry("iphone", in: &r))
        XCTAssertEqual(r.parts, before)
    }

    func testNewerReleaseDuringAnUpdate() {
        automatic = false
        let next = Plan.Target(commit: String(repeating: "c", count: 40), release: "1.6.0")
        step(desk())
        Plan.updateAll(&r)
        XCTAssertEqual(step(desk()), [.installDesk])
        running = ["desk"]
        XCTAssertEqual(step(desk(), target: next), [], "the old step still runs")
        XCTAssertTrue(r.owner)
        running = []
        apply(.failed("old news", next: nil), .installDesk)
        XCTAssertNotEqual(part("desk").state, .failed)
        XCTAssertEqual(step(desk(), target: next), [.installDesk])
        // The older app is in place, and the desk restarts now.
        apply(.done, .installDesk)
        XCTAssertNotNil(part("desk").since)
        XCTAssertNil(part("desk").asked)
        r.parts[0].since = nil
        step(desk(), target: .init(commit: old, release: "1.7.0"))
        XCTAssertFalse(r.owner, "no update ran")
    }

    func testSleepDoesNotCount() {
        step(relay())
        now += 7200
        Plan.slept(7200, &r)
        step(relay(.behind, update("building")))
        check("rk1", .updating, "Building")
    }

    // MARK: The iPhone

    func testPhoneAwayKeepsTheBuild() {
        step(phone())
        let b = Plan.Build(commit: new, path: "/x.app", profileMade: now, profileEnds: now + 365 * 86400)
        apply(.built(b), .buildPhone)
        for _ in 0..<5 {
            XCTAssertEqual(step(phone(), after: 300), [.installPhone(b)])
            Plan.began(.installPhone(b), .installing, in: &r, now: now)
            check("iphone", .updating, "Installing")
            apply(.waiting(Plan.phoneAway), .installPhone(b))
            XCTAssertEqual(step(phone(), after: 10), [])
            Plan.began(.installPhone(b), .installing, in: &r, now: now)
            check("iphone", .waiting, "Connect or unlock your iPhone")
        }
        // The profile of the kept app ended meanwhile.
        XCTAssertEqual(step(phone(), after: 366 * 86400), [.buildPhone])
    }

    func testFailedPhoneInstallBuildsAgainTheSecondTime() {
        step(phone())
        let b = Plan.Build(commit: new, path: "/x.app")
        apply(.built(b), .buildPhone)
        step(phone())
        apply(.failed("x", next: nil), .installPhone(b))
        XCTAssertEqual(step(phone(), after: 300), [.installPhone(b)])
        apply(.failed("x", next: nil), .installPhone(b))
        XCTAssertEqual(step(phone(), after: 600), [.buildPhone])
    }

    func testPhoneProfileIsRenewed() {
        step(phone())
        let year = Plan.Build(commit: new, path: "/x.app", profileMade: now, profileEnds: now + 365 * 86400)
        apply(.done, .installPhone(year))
        XCTAssertEqual(part("iphone").renewAt, now + 351 * 86400)
        XCTAssertEqual(step(phone(.current), after: 350 * 86400), [])
        check("iphone", .current, "")
        automatic = false
        step(phone(.current), after: 86400)
        check("iphone", .needsYou, "stops working on", "Update everything")
        automatic = true
        XCTAssertEqual(step(phone(.current)), [.buildPhone])
        apply(.built(year), .buildPhone)
        XCTAssertEqual(step(phone(.current)), [.installPhone(year)])
        apply(.done, .installPhone(year))
        // Xcode gave the same profile: one try each day.
        XCTAssertEqual(step(phone(.current)), [])
        check("iphone", .current, "The app on the iPhone stops working on")
        XCTAssertEqual(step(phone(.current), after: 86400), [.buildPhone])
        // A free account: 7 days.
        let week = Plan.Build(commit: new, path: "/x.app", profileMade: now, profileEnds: now + 7 * 86400)
        apply(.done, .installPhone(week))
        XCTAssertEqual(part("iphone").renewAt, now + 3.5 * 86400)
        // A build with no readable profile.
        apply(.done, .installPhone(.init(commit: new, path: "/x.app")))
        XCTAssertNil(part("iphone").renewAt)
    }

    func testPhoneWithAnUnknownVersion() {
        XCTAssertEqual(step(phone(.unknown, version: "")), [])
        check("iphone", .needsYou, "The version of iPhone is not known", "Try again")
        step(phone(.unknown, version: "1.4.0+dev"))
        check("iphone", .needsYou, "development build")
    }

    func testPhoneReports() throws {
        func d(_ name: String, _ version: String?, _ seen: Int) -> RelayStatus.Device {
            try! JSONDecoder().decode(RelayStatus.Device.self, from: JSONSerialization.data(withJSONObject: ["device": name, "version": version ?? "", "seen": seen] as [String: Any]))
        }
        XCTAssertNil(Plan.phone(in: [d("mac-desk", "1.4.0+\(old)", 9)], nil))
        XCTAssertEqual(Plan.phone(in: [d("iPhone", "", 9), d("iPhone", "1.4.0+\(old)", 3), d("My iPhone", "1.5.0+\(new)", 5)], nil)?.seen, 5)
        var p = Plan.Part(id: "iphone", name: "iPhone", kind: .phone, version: "1.5.0+\(new)")
        XCTAssertEqual(Plan.phoneVersion(d("iPhone", "1.4.0+\(old)", 5), p, t), "1.4.0+\(old)")
        // Two devices: the row stays with one, whichever calls last.
        let pad = d("iPad", "1.4.0+\(old)", 99)
        XCTAssertEqual(Plan.phone(in: [pad, d("iPhone", "1.4.0+\(old)", 3)], p)?.device, "iPhone")
        XCTAssertEqual(Plan.phone(in: [d("iPhone", "1.5.0+\(new)", 3), d("iPhone", "1.4.0+\(old)", 2)], p)?.seen, 3)
        XCTAssertEqual(Plan.phone(in: [d("iPhone", nil, 9), d("iPhone", "1.4.0+\(old)", 2)], p)?.seen, 2)
        p.device = "iPad"
        XCTAssertEqual(Plan.phone(in: [pad, d("iPhone", "1.4.0+\(old)", 100)], p)?.device, "iPad")
        // The one with the version that the desk installed is the one of build.env.
        p.installedCommit = new
        XCTAssertEqual(Plan.phone(in: [pad, d("iPhone", "1.5.0+\(new)", 3)], p)?.device, "iPhone")
        XCTAssertEqual(Plan.phoneVersion(pad, p, t), "1.4.0+\(old)", "without a time, the report counts")
        p.installed = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(Plan.phoneVersion(pad, p, t), "1.5.0+\(new)")
        let t = Plan.Target(commit: String(repeating: "c", count: 40), release: "1.6.0")
        XCTAssertEqual(Plan.phoneVersion(d("iPhone", "1.4.0+\(old)", 1599), p, t), p.version, "from before the install")
        XCTAssertEqual(Plan.phoneVersion(d("iPhone", "1.4.0+\(old)", 1600), p, t), "1.4.0+\(old)")
        XCTAssertEqual(Plan.phoneVersion(d("iPhone", nil, 1600), nil, t), "")
    }

    func testPhoneHold() {
        XCTAssertNil(Plan.phoneHold([("vm", 0), ("mac", 0)]))
        XCTAssertTrue(Plan.phoneHold([])!.contains("No relay answers"))
        XCTAssertEqual(Plan.phoneHold([("vm", nil), ("mac", 1)]), "Waits for an open request on mac")
        XCTAssertEqual(Plan.phoneHold([("vm", nil), ("mac", 0)]), "vm does not say if a request is open. Update vm first")
    }

    /// The desk installs a release one time. Retry installs it again.
    func testRetryInstallsTheIPhoneAppAgain() {
        step(phone())
        let b = Plan.Build(commit: new, path: "/x.app")
        apply(.done, .installPhone(b))
        XCTAssertEqual(step(phone(.current), after: 86400), [])
        XCTAssertTrue(Plan.retry("iphone", in: &r))
        XCTAssertEqual(step(phone(.current)), [.buildPhone])
        apply(.built(b), .buildPhone)
        XCTAssertEqual(step(phone(.current)), [.installPhone(b)])
        apply(.done, .installPhone(b))
        XCTAssertEqual(step(phone(.current)), [])
    }

    func testPhoneSetup() {
        let env = ["AGENT_SIGN_TEAM_ID": "T", "AGENT_SIGN_BUNDLE_ID": "b", "AGENT_SIGN_DEVICE": "d"]
        XCTAssertNil(Plan.blocked(.init(settings: env)))
        XCTAssertNil(Plan.blocked(.init(settings: env, battery: 30)))
        func text(_ s: Plan.PhoneSetup) -> String { "\(Plan.blocked(s)!)" }
        XCTAssertTrue(text(.init(xcode: false, settings: env)).contains("needs Xcode\""))
        XCTAssertTrue(text(.init(xcodegen: false, settings: env)).contains("brew install xcodegen"))
        XCTAssertTrue(text(.init()).contains("build.env.example"))
        XCTAssertTrue(text(.init(settings: env, identity: false)).contains("sign in"))
        XCTAssertEqual(Plan.blocked(.init(settings: env, battery: 29)), .waiting("The battery is at 29%. Connect this Mac to power", .battery))
        for k in env.keys {
            var e = env
            e[k] = ""
            XCTAssertTrue(text(.init(settings: e)).contains("do not have \(k)"))
        }
    }

    func testReadsBuildSettings() {
        XCTAssertEqual(Plan.settings("# x=1\nA=1\n B = \"two words\" \r\nC='3'\nnothing\nD=\n"), ["A": "1", "B": "two words", "C": "3", "D": ""])
    }

    func testBattery() {
        XCTAssertEqual(Plan.battery("Now drawing from 'Battery Power'\n -InternalBattery-0 (id=1)\t87%; discharging"), 87)
        XCTAssertNil(Plan.battery("Now drawing from 'AC Power'\n -InternalBattery-0 (id=1)\t7%; charging"))
        XCTAssertNil(Plan.battery("Now drawing from 'Battery Power'"))
    }

    func testReadsDevicectl() {
        func list(_ connection: String, _ mode: String = "enabled") -> Data {
            Data(#"{"result":{"devices":[{"identifier":"AB-1","hardwareProperties":{"udid":"0000-1"},"deviceProperties":{"developerModeStatus":"\#(mode)"},"connectionProperties":{\#(connection)}}]}}"#.utf8)
        }
        let good = #""tunnelState":"disconnected","pairingState":"paired""#
        XCTAssertNil(Plan.phoneBlock(list(good), device: "ab-1"))
        XCTAssertNil(Plan.phoneBlock(list(good), device: "0000-1"))
        XCTAssertEqual(Plan.phoneBlock(list(good), device: "other"), .waiting(Plan.phoneAway, .away))
        XCTAssertEqual(Plan.phoneBlock(list(#""tunnelState":"unavailable""#), device: "AB-1"), .waiting(Plan.phoneAway, .away))
        XCTAssertEqual(Plan.phoneBlock(Data(), device: "AB-1"), .waiting(Plan.phoneAway, .away))
        XCTAssertTrue("\(Plan.phoneBlock(list(#""pairingState":"unpaired""#), device: "AB-1")!)".contains("tap Trust"))
        XCTAssertTrue("\(Plan.phoneBlock(list(good, "disabled"), device: "AB-1")!)".contains("Developer Mode"))
        XCTAssertTrue(Plan.isLocked(Data(#"{"result":{"passcodeRequired":true}}"#.utf8)))
        XCTAssertFalse(Plan.isLocked(Data(#"{"result":{}}"#.utf8)))
        XCTAssertFalse(Plan.isLocked(Data()))
        let apps = Data(#"{"result":{"apps":[{"bundleIdentifier":"b","version":"1.5.0","bundleVersion":"7"},{"bundleIdentifier":"c"}]}}"#.utf8)
        XCTAssertEqual(Plan.installedApp(apps, bundleID: "b"), "1.5.0 (7)")
        XCTAssertEqual(Plan.installedApp(apps, bundleID: "c"), " ()")
        XCTAssertNil(Plan.installedApp(apps, bundleID: "d"))
    }

    func testProfileDates() throws {
        let made = Date(timeIntervalSince1970: 1_700_000_000), ends = Date(timeIntervalSince1970: 1_731_536_000)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["Name": "P", "CreationDate": made, "ExpirationDate": ends, "DeveloperCertificates": [Data([1]), Data([2])]] as [String: Any], format: .xml, options: 0)
        let d = try XCTUnwrap(Plan.profile(Data([0x30, 0x82, 0xff]) + plist + Data([0, 1, 2])))
        XCTAssertEqual(d.made, made)
        XCTAssertEqual(d.ends, ends)
        XCTAssertEqual(d.name, "P")
        XCTAssertEqual(d.certificate, Data([1]))
        XCTAssertEqual(Plan.certificateEnds("notAfter=Nov 13 22:13:20 2024 GMT"), ends)
        XCTAssertEqual(Plan.certificateEnds("notAfter=Dec  1 00:00:00 2027 GMT"), Date(timeIntervalSince1970: 1_827_619_200))
        XCTAssertNil(Plan.certificateEnds("unable to load certificate"))
        XCTAssertNil(Plan.profile(Data("x".utf8)))
        XCTAssertNil(Plan.profile(Data("<?xml ?><plist><dict/></plist>".utf8)))
    }

    // MARK: Texts

    func testTexts() {
        XCTAssertEqual(Plan.label("1.4.0+\(old)"), "1.4.0")
        XCTAssertEqual(Plan.label("1.4.0+dev"), "1.4.0 (development)")
        XCTAssertEqual(Plan.label("0.0.0+\(old)"), "aaaaaaa")
        XCTAssertEqual(Plan.label("dev+dev"), "development")
        XCTAssertEqual(Plan.label(""), "unknown")
        XCTAssertEqual(Plan.label("odd"), "odd")
        step(relay(.current), relay(.behind, update("idle", mode: "off"), id: "rk2", name: "long-name"), desk(crashed: true))
        XCTAssertEqual(Plan.report(r, automatic: true), """
        Update 1.5.0: 1 of 3 done. long-name needs you: turn updates on there, once. 1 more below.
        vm         1.4.0  up to date
        long-name  1.4.0  needs you: Updates are off on long-name. On long-name, run: sudo agent-sign-update enable \(new)
        desk       1.4.0  failed: This version crashed at launch, so the desk put the old one back. Wait for the next release, or choose Try again
        """)
        step(relay(.behind, update("idle", mode: "off")), relay(.behind, update("idle", mode: "off"), id: "rk2"))
        XCTAssertEqual(Plan.overall(r, automatic: true).sentence, "vm needs you: turn updates on there, once. 1 more below.")
        // A part that tries again by itself says when. Its line in the log does not.
        r = .init()
        step(relay())
        step(relay(.behind, update("failed", error: "git fetch failed", checked: 2)))
        let row = "The update on vm failed: git fetch failed", time = DeskState.timeFormat.string(from: now + 300)
        XCTAssertTrue(Plan.report(r, automatic: true, now: now).hasSuffix("\(row). The next try is at \(time)"))
        XCTAssertTrue(Plan.report(r, automatic: true, now: now + 300).hasSuffix(row))
        XCTAssertTrue(Plan.report(r, automatic: false, now: now).hasSuffix(row), "no try starts by itself")
        XCTAssertTrue(Plan.words(part()).hasSuffix(row))
        automatic = false
        step(relay(.behind, update("failed", error: "git fetch failed", checked: 2)), after: 300)
        check("rk1", .failed, "git fetch failed", "Update everything")
        XCTAssertEqual(Plan.clean("a\r\n\n"), "a")
        XCTAssertEqual(Plan.clean(""), "")
        XCTAssertEqual(Plan.clean(String(repeating: "x", count: 500)).count, 200)
    }

    func testRequests() {
        for q in [Plan.Request.all, .retry("my relay"), .upload] { XCTAssertEqual(Plan.Request(Substring(q.line)), q) }
        for bad in ["", "retry ", "x"] { XCTAssertNil(Plan.Request(Substring(bad))) }
    }

    /// What each part is built from. A path that is not in the repo any more would hide a change.
    func testPathsAreInTheRepo() throws {
        // The Linux harness copies only a part of the repo.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../..").standardizedFileURL
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("allowed_signers").path) else { throw XCTSkip("not in a checkout") }
        for k in [Plan.Kind.relay, .macRelay, .desk, .phone] {
            // The Mac scripts read the version there. check-app.sh comes with the script that calls it.
            XCTAssertTrue(Plan.paths(k).contains { "relay/deploy/version.sh".hasPrefix($0) })
            for p in Plan.paths(k) { XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(p).path), p) }
        }
    }
}
#endif
