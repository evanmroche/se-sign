import Foundation
import XCTest
@testable import AgentSignCore

/// The words of the card, the banners and the history.
final class CardTextTests: XCTestCase {
    let checks = CheckHardeningTests()
    let relay = "build-vm"

    static let refusals: [Refusal] = [
        .anotherRelay, .badID, .badBase64, .unknownKey, .notLogin, .loginNamesAnotherKey, .userName, .noUser, .noHostBinding,
        .anotherSession, .loginNamesAnotherHost, .hostKeyType, .hostSignature, .revoked(file: "~/.ssh/known_hosts"), .notSignature,
        .namespace("file"), .hash("sha256"), .noPayload, .payloadMismatch, .notGitObject, .hiddenCharacters, .notPublicKey,
        .certKeyType("ssh-rsa"), .renamed("lab"), .changed, .anotherRequest,
    ]
    static let troubles: [RelayTrouble] = [
        .noAnswer(after: 5), .noAnswer(after: nil), .offline, .notReached, .localNetworkBlocked, .maybeLocalNetwork, .behindProxy,
        .wrongSigner, .tooLarge, .wrongLocalAddress, .unpaired, .clock, .relayIsNewer, .relayIsOlder, .addressNotAllowed,
        .requestGone, .cannotSave, .notConfirmed, .otherKeyList, .keyHeld("git"), .removedNotSaved,
        .updatedByAnotherMac, .updaterBroken("raw"), .other("raw"),
    ]
    static let signTroubles: [SignTrouble] = [
        .lockout, .notSetUp, .keyDead, .keyMissing("git"), .macUnavailable, .noTouch, .agentUnreachable, .agentFailed("agent error 5"),
        .noLibrary(path: "/usr/local/lib/x"), .notAccepted, .relayRenamed(to: "lab"), .clockAhead, .other("raw"),
    ]
    static let pinSteps: [PINStep] = [.first, .reload, .wrong, .notAPIN, .stillRunning, .agentUnreachable, .noLibrary(path: "/x"), .blocked]
    static let endReasons: [EndReason] = [.keyRemoved, .deviceRemoved, .pairingChanged, .clientLeft, .relayStopped, .gone, .other(Claim("odd"))]
    static let phases: [RequestPhase] = [
        .loading, .notReady, .ready, .waitingForOwner(.biometry), .waitingForOwner(.password), .waitingForOwner(.yubiKey),
        .sending(.approve), .sending(.deny), .approved, .denied, .denyNotSent, .tooLate(by: "mac-desk"), .tooLate(by: nil),
        .elsewhere(.approve, on: "mac-desk"), .elsewhere(.deny, on: "mac-desk"), .elsewhere(.approve, on: nil),
        .timeUp(gaveUp: false), .timeUp(gaveUp: true), .expired, .notConfirmed(timeOver: false), .notConfirmed(timeOver: true),
        .refused, .changed, .noYubiKey(key: "yk-git"), .notPaired, .deviceLocked,
    ] + troubles.map { .loadFailed($0) } + signTroubles.map { .signFailed($0) } + pinSteps.map { .pin($0) } + endReasons.map { .ended($0) }

    // MARK: Refusals

    /// Each reason that a check gives has words of its own, on both devices.
    func testEveryRefusalHasWords() {
        for why in Self.refusals {
            for w in [DeviceWords.iPhone, .mac] {
                let t = CardText.refusal(why, relay: relay, w)
                XCTAssertTrue(t.fact.hasPrefix("Refused: "), "\(why)")
                XCTAssertNotEqual(t.fact, "Refused: \(why.technical)", "\(why)")
                XCTAssertEqual(t.sentence?.last, ".", "\(why)")
                XCTAssertEqual(t.tone, .danger)
            }
        }
        XCTAssertEqual(CardText.refusal(.payloadMismatch, relay: relay, .iPhone),
                       Words(.danger, "Refused: the message does not match", "The text sent for you to read is not what would be signed."))
        XCTAssertEqual(CardText.refusal(.revoked(file: "~/.ssh/known_hosts"), relay: relay, .mac),
                       Words(.danger, "Refused: this Mac marks the host key as revoked",
                             "A line in ~/.ssh/known_hosts says that this key must not be used."))
        XCTAssertEqual(CardText.refusal(.unknownKey, relay: relay, .mac).fact, "Refused: this key is not on this Mac")
        XCTAssertEqual(CardText.refusal(.other("Something new"), relay: relay, .iPhone), 
                       Words(.danger, "Refused: this app does not know the reason", "Update Agent Sign on this iPhone."))
    }

    /// The start value of a review must not look like a reason that was found.
    func testAReviewWithNoResultIsDamaged() {
        XCTAssertEqual(CardText.refusal(.other("Unknown request"), relay: relay, .iPhone).fact, "Refused: the request is damaged")
    }

    func testTheReviewKeepsItsReason() {
        let v = checks.git(Data("hi".utf8))
        XCTAssertEqual(v.refusal, .notGitObject)
        XCTAssertEqual(v.status, .refused("Payload is not a git object"))
        var other = v
        other.status = .refused("Another text")
        XCTAssertEqual(other.refusal, .other("Another text"))
        other.status = .approvable
        XCTAssertNil(other.refusal)
    }

    /// A tag with hidden characters is a tag, not a commit.
    func testARefusedTagIsATag() {
        let v = checks.git("object \(checks.objectID)\ntype commit\ntag v1\n\nx\u{202E}y\n")
        XCTAssertEqual(v.refusal, .hiddenCharacters)
        XCTAssertEqual(v.kind, .tag)
        XCTAssertEqual(CardText.banner(v).title, "Refused: Git tag")
        XCTAssertEqual(CardText.banner(v).body, "The message has hidden control characters. Press and hold to review.")
    }

    // MARK: Errors

    func testErrorsOfARelay() {
        func trouble(_ text: String, _ status: Int? = nil, unsigned: Bool = false, unreachable: Bool = false) -> RelayTrouble {
            var e = RelayError(text, status: status)
            e.unsigned = unsigned
            e.unreachable = unreachable
            return RelayTrouble(e, relay: "build-vm")
        }
        XCTAssertEqual(trouble("unauthorized", 401), .unpaired)
        // The relay knows this device: it must not ask for a new pairing.
        XCTAssertEqual(trouble("unauthorized: the clocks of this device and the relay differ by more than 2 minutes", 401), .clock)
        XCTAssertEqual(trouble("not found", 404), .requestGone)
        XCTAssertEqual(trouble("source address not allowed", 403), .addressNotAllowed)
        XCTAssertEqual(trouble("cannot save the token", 500), .cannotSave)
        XCTAssertEqual(trouble("build-vm is newer than this app. Update Agent Sign on this device", 401), .relayIsNewer)
        XCTAssertEqual(trouble("key name git is held by another device", 409), .keyHeld("git"))
        XCTAssertEqual(trouble("key Approve now is held by another device", 409), .other("key Approve now is held by another device"))
        XCTAssertEqual(trouble("anything", 502, unsigned: true), .behindProxy)
        // Without a signature the text is not the relay's word.
        XCTAssertEqual(trouble("not found", 404, unsigned: true), .wrongSigner)
        XCTAssertEqual(trouble("build-vm answered with more than 4 MiB", unsigned: true), .tooLarge)
        XCTAssertEqual(trouble("Cannot reach build-vm: x", unreachable: true), .notReached)
        XCTAssertEqual(trouble("the relay blocks this device now, but could not save that", 500), .removedNotSaved)
        XCTAssertEqual(CardText.pairingNotConfirmed(relay: relay, .iPhone).command, "sudo agent-sign unpair")
        XCTAssertEqual(trouble("new\ntext"), .other("new text"))
    }

    func testErrorsOfASignature() {
        XCTAssertEqual(SignTrouble(RelayError("bad signature", status: 400)), .notAccepted)
        XCTAssertEqual(SignTrouble(RelayError("bad certificate: the relay was renamed from old to new-1. Pair this device again", status: 400)),
                       .relayRenamed(to: "new-1"))
        XCTAssertEqual(SignTrouble(RelayError("bad certificate: the relay was renamed from a to B c. Pair this device again")), .notAccepted)
        XCTAssertEqual(SignTrouble(RelayError("bad certificate: the clock of this device is ahead of the relay's clock")), .clockAhead)
        XCTAssertNil(SignTrouble(RelayError("not found", status: 404)))
        var e = RelayError("bad signature")
        e.unsigned = true
        XCTAssertNil(SignTrouble(e), "a proxy said it")
    }

    func testWordsFollowTheDevice() {
        XCTAssertEqual(CardText.signing(.lockout, relay: relay, .init(.iPhone, .touchID)).fact, "Touch ID is locked")
        XCTAssertEqual(CardText.signing(.keyDead, relay: relay, .iPhone).sentence,
                       "Face ID was set up again on this iPhone. Make a new key in Agent Sign.")
        XCTAssertEqual(CardText.trouble(.relayIsNewer, relay: relay, .iPhone).fact, "build-vm runs a newer Agent Sign. Update this app.")
        XCTAssertEqual(CardText.trouble(.relayIsNewer, relay: relay, .mac).fact, "build-vm runs a newer Agent Sign. Update this Mac.")
        let raw = String(repeating: "x", count: 300)
        XCTAssertEqual(CardText.signing(.other(raw), relay: relay, .mac).sentence, String(raw.prefix(200)) + "…")
    }

    // MARK: Small parts

    func testTimes() {
        XCTAssertEqual([900, 3600, 14400, 28800].map(CardText.time), ["15 min", "1 h", "4 h", "8 h"])
        XCTAssertEqual([900, 3600, 28800].map(CardText.spokenTime), ["15 minutes", "1 hour", "8 hours"])
        XCTAssertEqual(CardText.timeLeft(48), "48 s left")
        XCTAssertEqual(CardText.spokenTimeLeft(1), "1 second left")
        XCTAssertEqual([1, 2, 3, 4, 11, 12, 13, 21, 22, 23, 111].map(CardText.ordinal),
                       ["1st", "2nd", "3rd", "4th", "11th", "12th", "13th", "21st", "22nd", "23rd", "111th"])
    }

    func testOneLineSaysTheHostFirst() throws {
        let pins = [try SSHPublicKey(blob: checks.core.hostBlob).fingerprint: "web-01"]
        XCTAssertEqual(CardText.oneLine(checks.login(user: "deploy", pins: pins)), "Log in to web-01 as deploy")
        XCTAssertEqual(CardText.oneLine(checks.login()), "Log in to an unknown host as root")
        XCTAssertEqual(CardText.oneLine(checks.login(pins: ["SHA256:x": "server"])), "Log in to a host with a different key as root")
        XCTAssertEqual(CardText.oneLine(checks.login(user: "root to db-02", pins: pins)), "Log in to web-01 with an unusual user name")
        XCTAssertEqual(CardText.oneLine(checks.git(checks.commit("Fix it\n"))), "Sign commit “Fix it”")
        XCTAssertEqual(CardText.oneLine(checks.git(checks.commit(""))), "Sign commit with no message")
        XCTAssertEqual(CardText.oneLine(checks.git("object \(checks.objectID)\ntype commit\ntag v1\n\nx\n")), "Sign tag “v1”")
        XCTAssertEqual(CardText.oneLine(checks.cert()), "Let build-vm log in to your servers")
        XCTAssertEqual(CardText.oneLine(checks.login { $0.binds = [] }), "Log in to a server")
        XCTAssertEqual(CardText.oneLine(checks.git(Data("hi".utf8))), "Git commit")
        let long = CardText.oneLine(checks.git(checks.commit(String(repeating: "word ", count: 100))))
        XCTAssertTrue(long.hasSuffix("…”"))
        XCTAssertLessThan(long.count, 140)
        XCTAssertEqual(CardText.windowTitle(checks.cert()), "Approval: Let build-vm log in to your servers")
    }

    /// The agent chose the subject, so the system prompt never has it.
    func testThePromptReason() {
        XCTAssertEqual(CardText.promptReason(checks.git(checks.commit("MARK\n")), picked: nil), "sign a commit")
        XCTAssertEqual(CardText.promptReason(checks.cert("yk-ca"), picked: 3600), "give SSH access for 1 h")
        XCTAssertEqual(CardText.promptReason(checks.cert("yk-ca"), picked: 77), "give SSH access for 15 min")
    }

    // MARK: Banners

    func testBannersPutTheDangerFirst() throws {
        let fp = try SSHPublicKey(blob: checks.core.hostBlob).fingerprint
        let bind = checks.core.bind(session: checks.session, forwarding: true)
        let hold = "Press and hold to review."
        let cases: [(Review, String, String)] = [
            (checks.login(user: "deploy", pins: [fp: "web-01"]), "Log in to web-01 as deploy", hold),
            (checks.git(checks.commit("Fix it\n")), "Sign commit “Fix it”", hold),
            (checks.git(checks.commit("")), "Sign commit with no message", hold),
            (checks.cert(), "Let build-vm log in to your servers", "You pick the time. \(hold)"),
            (checks.login(), "Unknown host: log in as root", "Agent Sign does not know the host key. \(hold)"),
            (checks.login(user: "a b"), "Unknown host: log in with an unusual user name", "Agent Sign does not know the host key. \(hold)"),
            (checks.login(pins: ["SHA256:x": "Server"]), "Different key: log in as root", "This is not the key you trust for Server. \(hold)"),
            (checks.login(pins: [fp: "web-01"]) { $0.binds = [bind] }, "Forwarded agent: web-01 as root", "Another machine may have asked. \(hold)"),
            (checks.git(checks.commit("Agent Sign release: 1.4.0\n")), "Release commit “1.4.0”", "It can update every part of Agent Sign. \(hold)"),
            (checks.login { $0.binds = [] }, "Refused: SSH login", "The login does not say which server it is for. \(hold)"),
        ]
        for (v, title, body) in cases {
            XCTAssertEqual(CardText.banner(v), .init(title, body), title)
        }
    }

    func testBannersOfAnEndAreQuiet() {
        let v = checks.login()
        XCTAssertEqual(CardText.banner(v, ended: .elsewhere(.approve, on: "mac-desk")), .init("SSH login: approved on mac-desk", "Nothing to do.", quiet: true))
        XCTAssertEqual(CardText.banner(v, ended: .elsewhere(.deny, on: "mac-desk")), .init("SSH login: denied on mac-desk", "Nothing to do.", quiet: true))
        XCTAssertEqual(CardText.banner(v, ended: .expired), .init("SSH login: expired", "Nobody answered. Nothing was signed.", quiet: true))
        for b in [CardText.Banner.unpaired, .empty, .over] { XCTAssertTrue(b.quiet, b.body) }
        for b in [CardText.Banner.raw, .noFetch(relay: "r"), .timeout(relay: "r")] { XCTAssertFalse(b.quiet, b.body) }
    }

    // MARK: Trust

    func testTrustSheet() {
        let pins = ["a": "web-01", "b": "prod"]
        func note(_ s: String) -> String? { CardText.Trust.note(HostName.choice(s, pins: pins), typed: s)?.fact }
        func button(_ s: String) -> String { CardText.Trust.button(HostName.choice(s, pins: pins), typed: s) }
        XCTAssertNil(note(""))
        XCTAssertNil(note("db-02"))
        XCTAssertEqual(note("pr0d"), "This looks like prod, which you trust with another key. Check each letter.")
        XCTAssertEqual(note("PROD"), "You trust another key as prod. This adds a second key for it.")
        XCTAssertEqual(note("a b"), "Use letters, digits, dot, dash and underscore only.")
        XCTAssertEqual(button(""), "Trust this key")
        XCTAssertEqual(button(" db-02 "), "Trust as “db-02”")
        XCTAssertEqual(button("Prod"), "Trust as a second key of “prod”")
        XCTAssertNil(CardText.Trust.compare("  ", with: "SHA256:abc"))
        XCTAssertEqual(CardText.Trust.compare("256 SHA256:abc root@x (ED25519)", with: "SHA256:abc"), CardText.Trust.same)
        XCTAssertEqual(CardText.Trust.compare("SHA256:abC", with: "SHA256:abc"), CardText.Trust.notSame)
        XCTAssertEqual(CardText.Trust.compare("SHA256:abcd", with: "SHA256:abc"), CardText.Trust.notSame)
    }

    // MARK: Words that promise too much

    /// The certificate stops only new logins, and no check here says that a request is safe.
    func testNoTextPromisesTooMuch() throws {
        var texts: [String] = []
        for w in [DeviceWords.iPhone, .mac] {
            texts += Self.refusals.flatMap { words(CardText.refusal($0, relay: relay, w)) }
            texts += Self.troubles.flatMap { words(CardText.trouble($0, relay: relay, w)) }
            texts += Self.signTroubles.flatMap { words(CardText.signing($0, relay: relay, w)) }
            for v in CardModelTests.reviews(checks) {
                texts += [CardText.oneLine(v), CardText.banner(v).title, CardText.banner(v).body]
                for p in Self.phases {
                    for time in v.durations.isEmpty ? [0] : v.durations {
                        var s = CardState(phase: p, timeLeft: 30, now: Date(timeIntervalSince1970: 0))
                        s.choices.showDetails = true
                        s.choices.pick(time)
                        texts += CardModelTests.strings(CardModel(v, relay: relay, state: s, words: w))
                    }
                }
            }
        }
        XCTAssertGreaterThan(texts.count, 1000)
        for t in Set(texts) {
            for bad in ["ends by itself", "one time", "one login", "access is on", "safe", "secure", "verified", "logged in"] {
                XCTAssertFalse(t.lowercased().contains(bad), "\(bad): \(t)")
            }
        }
    }

    private func words(_ w: Words) -> [String] { [w.fact, w.sentence, w.command].compactMap { $0 } }

    // MARK: History

    func testHistoryResults() {
        XCTAssertEqual(CardText.result(.notConfirmed), "Signed, not confirmed")
        XCTAssertEqual(CardText.result(.approvedOn("mac\ndesk")), "Approved on another device")
        XCTAssertEqual(CardText.result(.leftTo("iPhone")), "Left to iPhone")
        let all: [HistoryEntry.Result] = [.approved, .denied, .expired, .refused, .notConfirmed, .notKnown, .failed, .ended, .approvedOn("x"),
                                          .deniedOn("x"), .noTouch, .noAnswer, .noYubiKey, .noMorePINs, .notFetched, .leftTo("x")]
        XCTAssertEqual(all.filter { CardText.tone($0) == .ok }, [.approved])
        XCTAssertEqual(all.filter { CardText.tone($0) == .danger }, [.refused])
        XCTAssertEqual(HistoryEntry.result(.tooLate(by: "mac-desk")), .approvedOn("mac-desk"))
        for p: RequestPhase in [.loading, .ready, .sending(.approve), .timeUp(gaveUp: false), .notConfirmed(timeOver: false), .denyNotSent] {
            XCTAssertNil(HistoryEntry.result(p), "\(p)")
        }
        XCTAssertEqual(HistoryEntry.result(.timeUp(gaveUp: true)), .notKnown)
    }

    func testHistoryEntryKeepsClaimsApart() throws {
        let v = checks.git(Data(checks.commit("Fix it\n", author: "Ada " + String(repeating: "x", count: 5000) + " <a@x> 1 +0000").utf8),
                           remote: "git@github.com:acme/w.git")
        let r = checks.core.request(key: "git", data: Data(), publicKey: Data())
        let e = HistoryEntry(date: Date(timeIntervalSince1970: 50), v, request: r, relay: checks.core.relay, result: .approved,
                             asked: Date(timeIntervalSince1970: 40), words: .iPhone)
        let back = try JSONDecoder().decode(HistoryEntry.self, from: JSONEncoder().encode(e))
        XCTAssertEqual(back, e)
        guard case .request(let q) = back.content else { return XCTFail("no request") }
        XCTAssertEqual(q.act, "Sign commit “Fix it”")
        XCTAssertEqual(q.from?.value.whole, "dev on build-vm")
        XCTAssertEqual(q.claims.first { $0.label == "Steps" }?.steps?.programs.count, 3)
        XCTAssertEqual(q.checkedTitle, "What you sign")
        XCTAssertEqual(q.checked.map(\.label), ["Changes", "Author", "Committer", "Parent", "Tree", "Signed hash"])
        XCTAssertLessThan(q.checked[1].value.whole.count, 2100)
        XCTAssertEqual(q.claims.map(\.label), ["Repo", "Agent", "Folder", "Steps", "Command"])
        XCTAssertEqual(CardText.history(back).second, "Approved, build-vm")
        XCTAssertEqual(CardText.history(back, withKey: true).second, "Approved with git, build-vm")
    }

    func testHistoryKeepsTheReasonAndOtherLines() throws {
        let v = checks.login { $0.binds = [] }
        let r = checks.core.request(key: "login", data: Data(), publicKey: Data())
        let e = HistoryEntry(date: Date(), v, request: r, relay: checks.core.relay, result: .refused, asked: Date(), granted: 900, words: .iPhone)
        guard case .request(let q) = e.content else { return XCTFail("no request") }
        XCTAssertEqual(q.reason, "Refused: the login does not say which server it is for")
        XCTAssertNil(q.granted, "nothing was given")
        XCTAssertEqual(q.level, .refused)
        XCTAssertEqual(CardText.history(.init(date: Date(), .oldLine("1 Jan 10:00:00 Approved x"))).title, "1 Jan 10:00:00 Approved x")
        XCTAssertEqual(CardText.history(.init(date: Date(), .event(.removedHost, "web-01"))).title, "Removed host web-01")
        XCTAssertEqual(CardText.history(.init(date: Date(), .event(.replacedKeys, ""))).title, "Replaced all keys")
    }

    /// Stored text is cleaned again: the file can be changed.
    func testAStoredClaimIsCleaned() throws {
        let c = try JSONDecoder().decode(Claim.self, from: Data(#""a\u202e\nb""#.utf8))
        XCTAssertEqual(c.text, "a\u{FFFD} b")
    }
}
