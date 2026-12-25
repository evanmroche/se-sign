import Foundation
import LocalAuthentication
import XCTest
@testable import AgentSignCore

/// What the home screen says, from what the app knows.
final class HomeSnapshotTests: XCTestCase {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let time = TimeWords(now: now, locale: Locale(identifier: "en_GB"), timeZone: TimeZone(identifier: "UTC")!)
    private static let day: TimeInterval = 24 * 3600
    private typealias Entry = PhoneKeys.Entry

    private static func relay(_ name: String, _ change: (inout RelayState) -> Void = { _ in }) -> RelayState {
        let r = Relay(name: name, url: URL(string: "https://\(name).example.com")!, key: Data(repeating: UInt8(name.utf8.first!), count: 32).base64URL,
                      paired: now - 9 * day)
        var s = RelayState(relay: r, lastAnswer: now - 2)
        change(&s)
        return s
    }

    private static func fault(_ text: String, unreachable: Bool = false, unsigned: Bool = false, status: Int? = 400) -> RelayFault {
        var e = RelayError(text, status: unreachable ? nil : status)
        e.unreachable = unreachable
        e.unsigned = unsigned
        return RelayFault(e, at: now)
    }
    private static let away = fault("Cannot reach vm", unreachable: true)
    private static let unpaired = fault("unauthorized", status: 401)

    private static let good = PhoneKeys(signing: PhoneKey.defaults.map { Entry(key: $0) }, transport: Entry(key: .transport))

    /// Everything works.
    private static func ready(_ change: (inout HomeSnapshot) -> Void = { _ in }) -> HomeSnapshot {
        var h = HomeSnapshot(deviceName: "Ann’s iPhone", keys: good, relays: [relay("build-vm"), relay("mac-mini")],
                             app: AppLife(version: "1.4.0", channel: .appstore), time: time)
        change(&h)
        return h
    }

    private static func waiting(_ rid: String = "a", created: Int = 1_799_999_990, relay r: RelayState = relay("build-vm"),
                                facts: RequestFacts? = nil) -> WaitingRequest {
        var q = CoreTests().request(key: "login", data: Data(), publicKey: Data(), expires: 1_800_000_048)
        (q.id, q.created) = (rid, created)
        var v = Review(method: "login", status: .approvable, kindLabel: "", icon: "", verb: "", title: "", rows: [], body: [], unknownHostKey: nil, relayName: r.relay.name)
        v.kind = .login
        v.facts = facts
        return WaitingRequest(relay: r.relay, request: q, review: v)
    }

    // MARK: The status

    /// One row for each state, in the order of the table. Each row also holds the trouble of every row
    /// after it, so the first match is what counts.
    func testTheFirstMatchWins() {
        typealias Change = (inout HomeSnapshot) -> Void
        let old = Self.now - 600
        func first(_ change: @escaping (inout RelayState) -> Void) -> Change { { change(&$0.relays[0]) } }
        // The order is from the last state to the first: each one is added to those before it.
        let rows: [(id: String, title: String, button: HomeStatus.Action?, change: Change)] = [
            ("home.ready", "Ready", nil, { _ in }),
            ("home.checking", "Checking", nil, first { $0.isChecked = false }),
            ("home.nobanners", "Ready while open", .showRelay(rk: nil), { for i in $0.relays.indices { $0.relays[i].banners = .off } }),
            ("home.waiting1", "1 request waits", nil, { $0.waiting = [Self.waiting()] }),
            ("home.waiting3", "3 requests wait", nil, { $0.waiting = [Self.waiting(), Self.waiting("b"), Self.waiting("c")] }),
            ("home.testends", "Opens until about 29\u{A0}Jan\u{A0}2027", .openTestFlight, { $0.app = AppLife(version: "1.4.0", ends: Self.now + 14 * Self.day) }),
            ("home.profile", "Opens only until 18\u{A0}Jan\u{A0}2027", .showVersions, {
                $0.app = AppLife(version: "1.4.0", channel: .xcode, ends: Self.now + 3 * Self.day, began: Self.now - 4 * Self.day)
            }),
            ("home.keysstale", "build-vm has an old key list", .sendKeys(rk: Self.relay("build-vm").id), first {
                $0.relay.keysStale = true
                $0.keysMissing = old
            }),
            ("home.tokennotsent", "Banners cannot arrive", .sendAddress(rk: Self.relay("build-vm").id), first {
                $0.banners = .noAddress
                $0.addressMissing = old
            }),
            ("home.oneoffline", "Cannot reach mac-mini", .tryAgain, { $0.relays[1].fault = Self.away }),
            ("home.alloffline", "Cannot reach your relays", .tryAgain, { for i in $0.relays.indices { $0.relays[i].fault = Self.away } }),
            ("home.timesensitive", "Banners can be late", .openSettings, { $0.notices = .init(.allowed, timeSensitive: false) }),
            ("home.bannersoff", "Banners are off", .openSettings, { $0.notices = .init(.allowed, banners: false, timeSensitive: false) }),
            ("home.pushoff.denied", "Notifications are off", .openSettings, { $0.notices = .init(.denied, banners: false) }),
            ("home.pushoff.new", "Notifications are off", .allowNotifications, { $0.notices = .init(.notAsked) }),
            ("home.updateapp", "Update this app", .updateHelp, { $0.relays[1].status = RelayStatus(version: "2.0.0", commit: "", protocolNumber: 99) }),
            ("home.updateapp.testflight", "Update this app", .openTestFlight, { $0.app = AppLife(version: "1.4.0") }),
            ("home.updateapp.appstore", "Update this app", .openAppStore, { $0.app = AppLife(version: "1.4.0", channel: .appstore) }),
            ("home.unpaired", "Pair build-vm again", .pair, first { $0.fault = Self.unpaired }),
            ("home.norelay", "Pair a relay", .pair, { $0.relays = [] }),
            ("home.keymissing", "The connection key is missing", .makeKeys, { $0.keys.transport = nil }),
            ("home.nokeys", "A key is missing", .makeKeys, { $0.keys = PhoneKeys() }),
            ("home.unsafekey", "A key is not protected", .showKey("git"), {
                $0.keys = Self.good
                $0.keys.transport = nil
                $0.keys.signing[1].protection?.canBeCopied = true
            }),
            ("home.deadkeys", "Your keys no longer work", .replaceKeys, { $0.keys.signing[0].isDead = true }),
        ]
        var h = Self.ready()
        for r in rows {
            r.change(&h)
            let s = h.status
            XCTAssertEqual(s.id, r.id)
            XCTAssertEqual(s.title, r.title, r.id)
            XCTAssertEqual(s.buttons.first?.action, r.button, r.id)
            // The list of states and this table name the same ones.
            #if DEBUG
            XCTAssertTrue(SampleState.all.contains { $0.id == s.id }, r.id)
            #endif
        }
    }

    func testTheMarkOfEachState() {
        func tone(_ change: (inout HomeSnapshot) -> Void) -> Tone { Self.ready(change).status.tone }
        XCTAssertEqual(tone { _ in }, .ok)
        XCTAssertEqual(tone { $0.waiting = [Self.waiting()] }, .plain)
        XCTAssertEqual(tone { $0.relays[0].isChecked = false }, .busy)
        XCTAssertEqual(tone { $0.relays = [] }, .gray)
        XCTAssertEqual(tone { $0.relays[0].fault = Self.away }, .notice)
        XCTAssertEqual(tone { $0.relays[0].fault = Self.unpaired }, .danger)
        XCTAssertEqual(tone { $0.keys = PhoneKeys() }, .danger)
    }

    func testTexts() {
        func text(_ change: (inout HomeSnapshot) -> Void) -> String? { Self.ready(change).status.text }
        XCTAssertEqual(text { $0.keys.signing[1].protection?.canBeCopied = true },
                       "The Git signing key can be copied out of this iPhone. Delete it and make a new one.")
        XCTAssertEqual(text { $0.relays[0].fault = Self.unpaired },
                       "build-vm no longer knows this iPhone.")
        XCTAssertEqual(text { $0.relays[0].fault = Self.away }, "Is Tailscale or the VPN on? Is build-vm awake?")
        // An answer that is not a network error says why.
        XCTAssertEqual(text { $0.relays[0].fault = Self.fault("x", unsigned: true, status: 200) }, "The answer is not from build-vm.")
        XCTAssertEqual(text { $0.relays[0].fault = Self.fault("x", unsigned: true, status: 502) }, "build-vm is not answering behind its proxy.")
        for i in 0..<2 {
            XCTAssertEqual(text { h in for j in h.relays.indices { h.relays[j].banners = i == 0 ? .notPossible : .notAsked } },
                           ["No relay can send banners.", "Banners are off."][i] + " Keep this app open while your agent works.")
        }
        XCTAssertEqual(text {
            $0.relays[0].relay.keysStale = true
            $0.relays[0].keysMissing = Self.now - 600
            $0.relays[0].keyFault = Self.fault("key name git is held by another device", status: 409)
        }, "Another device on build-vm has a key named git. Delete or rename one of them.")
    }

    /// A state that Agent Sign repairs by itself, or that is normal, does not take the place of `Ready`.
    func testWhatIsNoTroubleYet() {
        func id(_ change: (inout HomeSnapshot) -> Void) -> String { Self.ready(change).status.id }
        XCTAssertEqual(id { ($0.relays[0].banners, $0.relays[0].addressMissing) = (.noAddress, Self.now - 599) }, "home.ready")
        XCTAssertEqual(id { ($0.relays[0].relay.keysStale, $0.relays[0].keysMissing) = (true, Self.now - 599) }, "home.ready")
        // Nobody wants a banner, so nobody needs the permission.
        XCTAssertEqual(id {
            $0.notices = .init(.denied)
            for i in $0.relays.indices { $0.relays[i].banners = .off }
        }, "home.nobanners")
        XCTAssertEqual(id { $0.notices = nil }, "home.ready")
        XCTAssertEqual(id { $0.app = AppLife(version: "1", ends: Self.now + 15 * Self.day) }, "home.ready")
        // A profile of 7 days in its first half.
        let week = AppLife(version: "1", channel: .xcode, ends: Self.now + 4 * Self.day, began: Self.now - 3 * Self.day)
        XCTAssertEqual(id { $0.app = week }, "home.ready")
        XCTAssertEqual(id { $0.app = AppLife(version: "1", channel: .xcode, ends: Self.now + 8 * Self.day, began: Self.now - 300 * Self.day) }, "home.ready")
        // One relay alone is not "your relays".
        XCTAssertEqual(id { ($0.relays = [Self.relay("vm") { $0.fault = Self.away }]) }, "home.oneoffline")
        // A request that ended does not wait.
        XCTAssertEqual(id {
            $0.waiting = [Self.waiting()]
            $0.waiting[0].end = .init(.expired, at: Self.now)
        }, "home.ready")
    }

    /// Before the first unlock after a restart, the keychain cannot be read. That is no missing key.
    func testAKeychainThatCannotBeReadIsNoMissingKey() {
        for reading in [HomeSnapshot.KeyReading.notYet, .failed] {
            let h = Self.ready { ($0.keys, $0.keyReading) = (PhoneKeys(), reading) }
            XCTAssertFalse(h.status.title.contains("missing"))
            XCTAssertEqual(h.keyRows, [], "no row says Missing")
            XCTAssertFalse(h.canAddKey)
            XCTAssertNotEqual(SettingsModel(h).connectionKey.tone, .danger)
        }
        XCTAssertEqual(Self.ready { $0.keyReading = .notYet }.status.title, "Checking")
        XCTAssertEqual(Self.ready { $0.keyReading = .failed }.status.title, "Agent Sign cannot read its keys")
        XCTAssertEqual(Self.ready { $0.keyReading = .failed }.status.buttons.map(\.action), [.tryAgain])
        // The setup does not ask for keys that can be there.
        let setup = Self.ready { ($0.keys, $0.relays, $0.keyReading, $0.setupState) = (PhoneKeys(), [], .notYet, SetupState(isOpen: true)) }.setup
        XCTAssertEqual(setup?.current, .pair)
    }

    /// The owner said yes to banners, and iOS must say yes too.
    func testTheSetupWaitsForTheAnswerOfIOS() {
        func setup(_ b: BannerState, _ p: NoticeSettings.Permission?, skipped: Set<SetupStep> = []) -> SetupModel? {
            Self.ready {
                $0.setupState = SetupState(isOpen: true, skipped: skipped)
                $0.relays = [Self.relay("vm") { $0.banners = b }]
                $0.notices = p.map { NoticeSettings($0) }
            }.setup
        }
        XCTAssertNil(setup(.on, .allowed)?.current)
        XCTAssertEqual(setup(.noAddress, .notAsked)?.current, .banners)
        XCTAssertEqual(setup(.on, .denied)?.current, .banners)
        XCTAssertEqual(setup(.on, .denied)?.noticesDenied, true)
        XCTAssertNil(setup(.on, .denied, skipped: [.banners])?.current)
        XCTAssertNil(setup(.off, .denied)?.current, "no banners, so the answer of iOS does not matter")
        XCTAssertEqual(setup(.off, .denied)?.noticesDenied, false)
        XCTAssertNil(setup(.on, nil)?.current)
    }

    /// The connection key has no row, so the status names it.
    func testAMissingConnectionKeyHasItsName() {
        let h = Self.ready { $0.keys.transport = nil }
        XCTAssertEqual(h.status.title, "The connection key is missing")
        XCTAssertEqual(h.status.buttons.map(\.action), [.makeKeys])
        XCTAssertNil(h.keyRows.first { $0.text != nil })
    }

    /// A relay that nobody asked through is not ready: perhaps no agent uses it.
    func testARelayWithNoRequestYetIsNotReady() {
        func home(_ change: @escaping (inout HomeSnapshot) -> Void = { _ in }) -> HomeSnapshot {
            Self.ready {
                $0.relays[0].hasAsked = false
                $0.keysToInstall = ["login"]
                change(&$0)
            }
        }
        let s = home().status
        XCTAssertEqual(s.id, "home.firstrequest")
        XCTAssertEqual(s.tone, .notice)
        XCTAssertEqual(s.text, "build-vm never sent one.")
        XCTAssertEqual(s.buttons.map(\.action), [.connectAgent])
        XCTAssertNil(home { $0.relays = [$0.relays[0]] }.status.text)
        XCTAssertEqual(home { $0.relays[0].isChecked = false }.status.id, "home.firstrequest")
        XCTAssertEqual(home { $0.relays[0].fault = Self.away }.status.id, "home.oneoffline", "first the way to the relay")
        XCTAssertEqual(home { $0.waiting = [Self.waiting()] }.status.id, "home.waiting1")
        // The next step after it.
        XCTAssertEqual(home { $0.relays[0].hasAsked = true }.status.id, "home.install")
        XCTAssertEqual(home { ($0.relays[0].hasAsked, $0.keysToInstall) = (true, ["ssh-ca"]) }.status.id, "home.ready", "that key is a choice")
        XCTAssertEqual(home().agentLine?.tone, .busy)
        XCTAssertEqual(Self.ready().agentLine?.tone, .ok)
        // The setup waits for the same thing.
        let setup = home { ($0.setupState, $0.relays) = (SetupState(isOpen: true), [$0.relays[0]]) }.setup
        XCTAssertEqual(setup?.current, .agent)
        XCTAssertEqual(home { ($0.setupState, $0.relays) = (SetupState(isOpen: true), []) }.setup?.current, .pair)
    }

    func testAnEndedRequestDoesNotWait() {
        let h = Self.ready {
            $0.waiting = [Self.waiting()]
            $0.waiting[0].end = .init(.expired, at: Self.now)
        }
        XCTAssertEqual(h.waitingText, "No requests waiting")
        XCTAssertEqual(h.waitingRows.map(\.hasEnded), [true])
    }

    /// The row stays until the owner says that each key is installed. A key that is gone does not count.
    func testTheKeysToInstall() {
        XCTAssertNil(Self.ready().installText)
        XCTAssertEqual(Self.ready { $0.keysToInstall = ["login", "git"] }.installText, "2 keys are not installed yet")
        XCTAssertEqual(Self.ready { $0.keysToInstall = ["login", "login-old"] }.installText, "1 key is not installed yet")
        XCTAssertNil(Self.ready { ($0.keysToInstall, $0.keyReading) = (["login"], .failed) }.installText)
    }

    /// Logins work when only the key for commits is left.
    func testTheStatusSaysWhatDoesNotWorkYet() {
        func text(_ keys: [String]) -> String? { Self.ready { $0.keysToInstall = keys }.status.text }
        XCTAssertEqual(text(["login", "git"]), "Until then, logins fail.")
        XCTAssertEqual(text(["login"]), "Until then, logins fail.")
        XCTAssertEqual(text(["git", "ssh-ca"]), "Until then, GitHub shows your commits as Unverified.")
        // A second key: the first one still works.
        func second(_ names: [String]) -> HomeStatus {
            Self.ready { h in
                h.keys.signing += names.map { Entry(key: PhoneKey(name: $0)!) }
                h.keysToInstall = names
            }.status
        }
        XCTAssertEqual(second(["login-work"]).title, "Install the key")
        XCTAssertEqual(second(["login-work"]).text, "Until then, it does not work.")
        XCTAssertEqual(second(["git-work"]).text, "Until then, it does not work.", "git signs with the first key")
        XCTAssertEqual(second(["login-work", "git-work"]).text, "Until then, they do not work.")
        XCTAssertEqual(second(["login", "login-work"]).text, "Until then, logins fail.")
        XCTAssertEqual(second(["login-work", "git"]).text, "Until then, GitHub shows your commits as Unverified.")
    }

    func testASetupWithNoRelayHasNoLastScreen() {
        func setup(_ skipped: Set<SetupStep>, relays: [RelayState]) -> SetupModel? {
            Self.ready { ($0.setupState, $0.relays) = (SetupState(isOpen: true, skipped: skipped), relays) }.setup
        }
        XCTAssertEqual(setup([.pair], relays: [])?.isEmpty, true)
        XCTAssertEqual(setup([], relays: [])?.isEmpty, false)
        XCTAssertEqual(setup([], relays: [Self.relay("vm")])?.isEmpty, false)
    }

    func testTheSetup() {
        func setup(_ skipped: Set<SetupStep>, _ change: (inout HomeSnapshot) -> Void) -> SetupModel? {
            Self.ready {
                $0.setupState = SetupState(isOpen: true, skipped: skipped)
                change(&$0)
            }.setup
        }
        let new: (inout HomeSnapshot) -> Void = { ($0.keys, $0.relays) = (PhoneKeys(), []) }
        let asked: (inout HomeSnapshot) -> Void = { $0.relays = [Self.relay("vm") { $0.banners = .notAsked }] }
        XCTAssertEqual(setup([], new)?.steps.map(\.state), [.now, .later, .later, .later])
        XCTAssertEqual(setup([.keys], new)?.steps.map(\.state), [.skipped, .now, .later, .later])
        XCTAssertEqual(setup([]) { $0.relays = [] }?.current, .pair)
        XCTAssertNil(setup([.pair]) { $0.relays = [] }?.current, "no relay, so nothing to ask about banners")
        XCTAssertEqual(setup([], asked)?.current, .banners)
        XCTAssertNil(setup([.banners], asked)?.current)
        for b in [BannerState.off, .notPossible, .on] {
            XCTAssertEqual(setup([]) { $0.relays = [Self.relay("vm") { $0.banners = b }] }?.steps.map(\.state), [.done, .done, .done, .done])
        }
        // A skipped step that is done later is done.
        XCTAssertEqual(setup([.keys, .pair]) { _ in }?.steps[0].state, .done)
        XCTAssertNil(Self.ready(new).setup, "a closed setup does not come back by itself")
        XCTAssertEqual(SetupModel.keys.map(\.use).count, 3)
    }

    func testWhenTheSetupOpens() throws {
        defer { Store.testDefaults = nil }
        for (hasKeys, hasRelay, opens) in [(false, false, true), (true, false, false), (false, true, false)] {
            Store.testDefaults = try XCTUnwrap(MemoryDefaults(suiteName: nil))
            if hasRelay { Store.relays = [Self.relay("vm").relay] }
            Store.startSetup(hasKeys: hasKeys)
            XCTAssertEqual(Store.setup?.isOpen, opens)
        }
        // The app ended after the first step: the setup goes on at the next start.
        Store.testDefaults = try XCTUnwrap(MemoryDefaults(suiteName: nil))
        Store.startSetup(hasKeys: false)
        Store.setup?.skipped = [.pair]
        Store.startSetup(hasKeys: true)
        XCTAssertEqual(Store.setup, SetupState(isOpen: true, skipped: [.pair]))
    }

    // MARK: Rows

    func testWaitingRows() {
        func login(_ host: LoginFacts.Host) -> RequestFacts {
            .login(LoginFacts(host: host, fingerprint: "SHA256:x", account: "root", service: "ssh-connection", isCertificate: false, namesHostKey: true, forwarded: false))
        }
        var h = Self.ready { $0.waiting = [Self.waiting(facts: login(.unknown)), Self.waiting("b", facts: login(.trusted("web-01")))] }
        h.clockAhead = [Self.relay("build-vm").id: -3]
        let r = h.waitingRows
        XCTAssertEqual(r[0].act, "Log in to an unknown host as root")
        XCTAssertEqual(r[0].second, "build-vm, unknown host key")
        XCTAssertEqual(r[0].trailing, "45 s left")
        XCTAssertEqual(r[0].tone, .danger)
        XCTAssertEqual(r[0].spoken, "Log in to an unknown host as root, build-vm, unknown host key, 45 seconds left")
        XCTAssertEqual([r[1].act, r[1].second], ["Log in to web-01 as root", "build-vm"])
        h.waiting[0].end = .init(.deniedOn("mac-desk"), at: Self.now)
        XCTAssertEqual(h.waitingRows[0].trailing, "Denied on mac-desk")
        XCTAssertEqual(h.waitingRows[0].tone, .gray)
        XCTAssertTrue(h.waitingRows[0].hasEnded)
        h.waiting[1].review.refuse(.badID)
        XCTAssertEqual(h.waitingRows[1].second, "build-vm, refused")
        XCTAssertEqual(h.waitingRows[1].tone, .danger)

        XCTAssertNil(h.waitingText)
        XCTAssertEqual(Self.ready().waitingText, "No requests waiting")
        XCTAssertEqual(Self.ready { for i in $0.relays.indices { $0.relays[i].isChecked = false } }.waitingText, "Asking 2 relays")
        XCTAssertNil(Self.ready { $0.relays[0].fault = Self.away }.waitingText, "nobody knows what waits there")
    }

    func testAccessRows() {
        let h = Self.ready { h in
            h.access = [("long", 239 * 60.0), ("over", -1), ("short", 13 * 60 + 1)].map {
                OpenAccess(id: $0.0, relay: "build-vm", rk: "1", key: "ssh-ca", until: Self.now + $0.1)
            }
            h.accessGiven = 3
        }
        XCTAssertEqual(h.accessRows.map(\.left), ["14 min", "3 h 59 min"])
        XCTAssertEqual(h.accessRows[0].title, "build-vm can log in")
        XCTAssertEqual(h.accessRows[0].second, "New logins until 08:13")
        XCTAssertEqual(h.accessFooter?.command, "agent-sign-lock")
        XCTAssertEqual(h.accessFooter?.sentence, nil)
        var later = h
        later.accessGiven = 4
        XCTAssertNil(later.accessFooter)
    }

    func testRelayRows() {
        func text(_ change: @escaping (inout RelayState) -> Void) -> String { Self.ready { $0.relays = [Self.relay("vm", change)] }.relayRows[0].text }
        XCTAssertEqual(text { _ in }, "Connected")
        XCTAssertEqual(text { $0.isChecked = false }, "Checking")
        XCTAssertEqual(text { $0.fault = Self.away }, "Cannot reach. Last answer 07:59")
        XCTAssertEqual(text { ($0.fault, $0.lastAnswer) = (Self.away, Self.now - Self.day) }, "Cannot reach. Last answer 14 Jan 2027, 08:00")
        XCTAssertEqual(text { ($0.fault, $0.lastAnswer) = (Self.away, nil) }, "Cannot reach. Never answered")
        XCTAssertEqual(text { $0.relay.keysStale = true }, "Has an old key list")
        XCTAssertEqual(text { $0.fault = Self.unpaired }, "Does not know this iPhone. Pair it again.")
        XCTAssertEqual(text { $0.fault = Self.fault("x", unsigned: true, status: 200) }, "The answer is not from vm.")
        XCTAssertEqual(text { $0.status = RelayStatus(version: "2", commit: "", protocolNumber: 99) }, "Runs a newer Agent Sign. Update this app.")
        XCTAssertEqual(text { $0.fault = Self.fault("source address not allowed", status: 403) }, "vm does not allow this network address. Check allow_from.")
    }

    func testKeyRows() {
        var h = Self.ready { $0.keys.signing.append(Entry(key: PhoneKey(name: "login-work")!)) }
        XCTAssertEqual(h.keyRows.map(\.name), ["SSH login key", "Git signing key", "SSH access key", "SSH login key, work"])
        XCTAssertTrue(h.keyRows.allSatisfy { $0.text == nil && $0.tone == .ok })
        XCTAssertTrue(h.canAddKey)
        h.keys.signing[0].isDead = true
        XCTAssertEqual(h.keyRows[0].text, "Does not work")
        XCTAssertFalse(h.canAddKey)
        h.keys = PhoneKeys(transport: Entry(key: .transport))
        XCTAssertEqual(h.keyRows.map(\.text), ["Missing", "Missing", "Missing"])
    }

    // MARK: Pages

    func testTheRelayPage() {
        func page(_ change: @escaping (inout RelayState) -> Void, _ home: (inout HomeSnapshot) -> Void = { _ in }) -> RelayPageModel {
            var h = Self.ready { $0.relays = [Self.relay("vm", change), Self.relay("b") { $0.status = RelayStatus(version: "1.5.0+x", commit: "c5") }] }
            home(&h)
            return RelayPageModel(h.relays[0], in: h)
        }
        var p = page { $0.relay.device = "phone" }
        XCTAssertEqual(p.connection, StateLine(.ok, "Connected", "Last answer 2\u{00A0}s ago"))
        XCTAssertEqual(p.keyList, StateLine(.ok, "Key list", "Up to date"))
        XCTAssertEqual(p.banners, StateLine(.ok, "Banners", "On, sent by vm"))
        XCTAssertNil(p.version)
        XCTAssertNil(p.footer)
        XCTAssertEqual(p.facts[0].value, "vm.example.com")
        XCTAssertEqual(p.facts.map(\.label), ["Address", "Relay ID", "Name for relays", "Paired"])
        p = page { $0.fault = Self.away }
        XCTAssertEqual(p.connection.text, "Last answer 07:59. The address did not answer. Is Tailscale or the VPN on?")
        XCTAssertNotNil(p.footer)
        XCTAssertEqual(p.facts.last?.label, "Technical reason")
        p = page {
            $0.relay.keysStale = true
            $0.unsentKeys = ["login-work"]
        }
        XCTAssertEqual(p.keyList.text, "Not sent: the login-work key is new")

        let banners: [(BannerState, String?, RelayPageModel.BannerAction?)] = [
            (.off, "Off", .turnOn), (.notAsked, "Off", .turnOn), (.notPossible, "Not possible", nil),
            (.noAddress, nil, .sendAddress), (.failing, "Requests still show in this app.", .askToTurnOff),
        ]
        for (state, text, action) in banners {
            p = page { $0.banners = state }
            XCTAssertEqual(p.banners.text, text)
            XCTAssertEqual(p.bannerAction, action)
        }
        p = page({ _ in }, { $0.notices = .init(.denied) })
        XCTAssertEqual(p.banners.text, "Notifications are off on this iPhone")

        func version(_ v: String, _ u: RelayStatus.Update = .init(mode: "on", state: "idle"), away: Bool = false) -> StateLine? {
            page {
                $0.status = RelayStatus(version: v, commit: "c4", update: u)
                if away { $0.fault = Self.away }
            }.version
        }
        XCTAssertEqual(version("1.5.0"), StateLine(.ok, "Version 1.5.0", "Up to date"))
        XCTAssertEqual(version("1.10.0")?.text, "Up to date", "10 is more than 5")
        XCTAssertEqual(version("1.4.0"), StateLine(.gray, "Version 1.4.0", "Behind. The newest release is 1.5.0."))
        XCTAssertEqual(version("1.4.0", .init(mode: "on", state: "building", target: "c5")), StateLine(.busy, "Version 1.4.0", "Updating to 1.5.0: building"))
        XCTAssertEqual(version("1.4.0", .init(mode: "off", state: "off"))?.tone, .notice)
        XCTAssertEqual(version("1.4.0", .init(mode: "on", state: "failed", target: "c5", error: "the relay did not stay up"))?.text, "1.5.0 did not start, so 1.4.0 is back.")
        XCTAssertEqual(version("1.4.0", .init(mode: "on", state: "failed", target: "zz", error: "x"))?.text, "The new version could not be installed. It stays on 1.4.0.")
        XCTAssertEqual(version("1.4.0", away: true), StateLine(.gray, "Version 1.4.0", "Last answer 07:59"))
    }

    func testTheKeyPage() {
        let h = Self.ready { $0.keys.signing = [Entry(key: .login)] }
        var p = KeyPageModel(h.keys.signing[0], publicKey: "line", fingerprint: "SHA256:x", home: h)
        XCTAssertEqual(p.state, StateLine(.ok, "Works"))
        XCTAssertFalse(p.protection.contains { $0.isBad })
        XCTAssertNotNil(p.deleteRefusal, "the last key")
        p = KeyPageModel(Entry(key: .git, protection: KeyProtection(inEnclave: false, canBeCopied: true, canSync: true, needs: .nothing)), publicKey: nil, fingerprint: nil, home: h)
        XCTAssertEqual(p.state.title, "Not protected")
        XCTAssertNotNil(p.state.text)
        XCTAssertTrue(p.canReplace)
        XCTAssertEqual(p.protection.filter(\.isBad).map(\.value), ["Not in the Secure Enclave", "Yes", "Nothing", "Can sync"])
        p = KeyPageModel(Entry(key: .git, isDead: true), publicKey: nil, fingerprint: nil, home: h)
        XCTAssertTrue(p.canReplace)
        p = KeyPageModel(Entry(key: .git, protection: nil), publicKey: nil, fingerprint: nil, home: h)
        XCTAssertEqual(p.state.title, "Missing")
        XCTAssertTrue(p.canMake)
        XCTAssertFalse(p.canReplace)
        XCTAssertEqual(p.protection.map(\.label), ["Name"])
    }

    func testTheHosts() {
        var hosts = TrustedHosts(names: ["SHA256:old": "db"])
        hosts.trust("SHA256:a", as: "web-01", relay: "build-vm", at: Self.now)
        hosts.trust("SHA256:b", as: "web-01", at: Self.now)
        let list = HostsModel(hosts, time: Self.time)
        XCTAssertEqual(list.rows.map(\.name), ["db", "web-01"])
        XCTAssertEqual(list.rows.map(\.second), ["Trusted before this version", "2 keys"])
        XCTAssertEqual(HostPageModel(list.rows[1], hosts, time: Self.time).keys.map(\.text),
                       ["Trusted 15 Jan 2027, on a request from build-vm", "Trusted 15 Jan 2027"])
    }

    // MARK: Versions

    func testVersions() {
        func page(_ channel: AppLife.Channel, _ version: String = "1.4.0", relay v: String? = "1.4.0", newer: Bool = false) -> VersionsModel {
            VersionsModel(Self.ready {
                $0.app = AppLife(version: version, channel: channel, ends: Self.now + 40 * Self.day)
                $0.relays = [Self.relay("vm") { r in r.status = v.map { RelayStatus(version: $0, commit: "", protocolNumber: newer ? 99 : 1) } }]
            })
        }
        XCTAssertEqual(page(.xcode).id, "detail.version")
        XCTAssertEqual(page(.xcode, relay: nil).id, "detail.version.norelay")
        XCTAssertEqual(page(.xcode, relay: "1.5.0").id, "detail.version.older")
        XCTAssertEqual(page(.xcode, newer: true).steps.count, 3)
        XCTAssertEqual(page(.testflight).first, StateLine(.ok, "Agent Sign 1.4.0"))
        XCTAssertEqual(page(.testflight).facts.map(\.value), ["TestFlight", "24 Feb 2027"])
        XCTAssertEqual(page(.testflight, relay: "1.5.0").button?.action, .openTestFlight)
        XCTAssertEqual(page(.testflight, relay: "1.5.0").first.text, "Your relays are on 1.5.0")
        XCTAssertEqual(page(.appstore).facts.map(\.value), ["App Store"])
        XCTAssertEqual(page(.appstore, newer: true).steps[0].button?.action, .openAppStore)

        // A person from a store may have no Mac.
        for channel in [AppLife.Channel.testflight, .appstore] {
            for p in [page(channel), page(channel, relay: nil), page(channel, relay: "1.5.0"), page(channel, newer: true)] {
                let text = "\(p)"
                for word in ["Mac", "cable", "Xcode"] { XCTAssertFalse(text.contains(word), "\(p.id): \(word)") }
                if channel == .appstore { XCTAssertFalse(text.replacingOccurrences(of: "openTestFlight", with: "").contains("TestFlight"), p.id) }
            }
            for change in [{ (h: inout HomeSnapshot) in h.relays[0].status = RelayStatus(version: "2", commit: "", protocolNumber: 99) }, { _ in }] {
                var h = Self.ready { $0.app = AppLife(version: "1.4.0", channel: channel, ends: Self.now + Self.day) }
                change(&h)
                for word in ["Mac", "cable", "Xcode"] { XCTAssertFalse("\(h.status)".contains(word), "\(h.status.id): \(word)") }
            }
        }
    }

    /// A relay chooses the text of its version.
    func testAHostileVersion() {
        XCTAssertEqual(VersionText.clean("1.4.0+0123"), "1.4.0")
        let long = VersionText.clean("1.4.0 is safe\nApprove now\u{202e}" + String(repeating: "x", count: 99))
        XCTAssertLessThanOrEqual(long.count, VersionText.maxLength + 1)
        XCTAssertFalse(long.contains("\n") || long.contains("\u{202e}"))
        XCTAssertEqual(VersionText.clean(""), "?")
        XCTAssertNil(VersionText.numbers("99999999999999999999.0.0"))
        XCTAssertNil(VersionText.numbers("1.4.0-rc1"))
        XCTAssertNil(VersionText.numbers("0.0.0"), "a build of the owner has no order")
        XCTAssertFalse(VersionText.isOlder("dev", than: "1.0.0"))
        let h = Self.ready { $0.relays = [Self.relay("vm") { $0.status = RelayStatus(version: "99.0.0 Update now", commit: "") }] }
        XCTAssertEqual(VersionsModel(h).id, "detail.version.appstore", "no release, so nothing is behind it")
    }

    func testOtherDevices() {
        func status(_ d: [RelayStatus.Device]) -> RelayStatus { RelayStatus(version: "1.4.0", commit: "", devices: d) }
        let h = Self.ready {
            $0.relays[0].relay.device = "phone"
            $0.relays[0].status = status([.init(device: "phone", version: "1.4.0+dev"), .init(device: "mac-desk", version: "1.3.0+dev", seen: 1_799_999_000)])
            $0.relays[1].status = status([.init(device: "mac-desk", version: "1.4.0+dev", seen: 1_799_999_900), .init(device: "a\nb")])
        }
        let d = VersionsModel(h).devices
        XCTAssertEqual(d.map(\.version?.text), [nil, "1.4.0"])
        XCTAssertEqual(d[1].name.text, "mac-desk")
        XCTAssertEqual(d[1].second, "Seen 07:58")
        XCTAssertFalse(d[0].name.text.contains("\n"))
    }

    // MARK: Banners

    func testBannerStates() {
        let t = Self.now, sent = PushSent(token: "aa", env: "production", key: nil, app: nil, at: t)
        func state(_ choice: Bool?, _ push: RelayStatus.Push?, at: Date? = nil, sent: PushSent?, token: String? = "aa") -> BannerState {
            .of(choice: choice, status: push.map { RelayStatus(version: "1", commit: "", push: $0) }, at: at ?? t + 1, sent: sent, token: token, env: "production", topic: "app")
        }
        let ok = RelayStatus.Push(mode: "direct", topic: "app", state: "ok")
        XCTAssertEqual(state(nil, ok, sent: nil), .notAsked)
        XCTAssertEqual(state(true, ok, sent: sent), .on)
        XCTAssertEqual(state(false, ok, sent: sent), .off)
        XCTAssertEqual(state(true, ok, sent: nil), .noAddress)
        XCTAssertEqual(state(true, ok, sent: sent, token: "bb"), .noAddress)
        XCTAssertEqual(state(true, ok, sent: sent, token: nil), .noAddress)
        XCTAssertEqual(state(true, nil, sent: sent), .on, "an older relay does not say")
        for p in [RelayStatus.Push(mode: "off", state: "off"), .init(mode: "direct", topic: "other", state: "ok"), .init(mode: "gateway", state: "ok")] {
            XCTAssertEqual(state(true, p, sent: sent), .notPossible)
        }
        let lost = RelayStatus.Push(mode: "direct", topic: "app", state: "no_address")
        XCTAssertEqual(state(true, lost, sent: sent), .noAddress)
        XCTAssertEqual(state(true, lost, at: t - 1, sent: sent), .on, "from before the last send")
        XCTAssertEqual(state(true, .init(mode: "direct", topic: "app", state: "failing"), sent: sent), .failing)
        XCTAssertEqual([nil, ok, lost, .init(mode: "off", state: "off")].map { BannerOffer.of($0, topic: "app") }, [.olderRelay, .direct, .direct, .notPossible])
    }

    // MARK: One thing at a time

    private struct Sheet: Identifiable { var id: String }

    func testTheScreenQueue() {
        var q = ScreenQueue<Sheet, String>()
        q.show(Sheet(id: "a"))
        q.show(Sheet(id: "pair"))
        q.show(Sheet(id: "b"), first: true)
        q.show(Sheet(id: "a"))
        q.say("done")
        XCTAssertEqual(q.all.map(\.id), ["a", "b", "pair"], "the open one stays, and none is there twice")
        XCTAssertNil(q.notice)
        // A card that is done closes only itself.
        q.close("b")
        XCTAssertEqual(q.sheet?.id, "a")
        q.close("a")
        XCTAssertNil(q.sheet)
        XCTAssertNil(q.notice, "the sheet still moves away")
        q.show(Sheet(id: "c"), first: true)
        XCTAssertNil(q.sheet)
        q.closed()
        XCTAssertEqual(q.notice, "done")
        XCTAssertNil(q.sheet)
        q.closeNotice()
        XCTAssertNil(q.notice)
        XCTAssertNil(q.sheet, "the notice still moves away")
        q.closed()
        XCTAssertEqual(q.sheet?.id, "c")
        q.close("c")
        q.closed()
        XCTAssertEqual(q.sheet?.id, "pair")
    }

    func testLinksAndObstacles() {
        func why(_ link: String) -> String? { do { _ = try PairingLink(link); return nil } catch { return PhoneText.badLink(error).fact } }
        XCTAssertEqual(why("https://example.com"), "This is not an Agent Sign pairing link.")
        XCTAssertEqual(why("agentsign://pair?v=2"), "This link needs a newer Agent Sign.")
        XCTAssertEqual(why("agentsign://pair?v=1&name=vm"), "The link is not complete.")
        XCTAssertEqual(why("agentsign://pair"), "The link is not complete.")
        XCTAssertEqual(Biometry.obstacle(.passcodeNotSet)?.fact, "Set a passcode on this iPhone first.")
        XCTAssertEqual(Biometry.obstacle(.biometryNotEnrolled)?.fact, "Set up Face ID first.")
        XCTAssertNil(Biometry.obstacle(.biometryLockout))
    }
}

/// Makes, deletes and replaces keys, with a keychain in memory.
@MainActor
final class KeyChangerTests: XCTestCase {
    private var keys = PhoneKeys()
    private var steps: [String] = []
    private var fails: Set<String> = []
    private var owner: () async throws -> Void = {}
    private var relays = ["build-vm"]

    override func setUp() async throws {
        Store.testDefaults = try XCTUnwrap(MemoryDefaults(suiteName: nil))
        keys = PhoneKeys(signing: PhoneKey.defaults.map { .init(key: $0) }, transport: .init(key: .transport))
    }
    override func tearDown() async throws { Store.testDefaults = nil }

    private func changer() -> KeyChanger {
        var s = KeyChanger.Services()
        s.health = { [unowned self] in keys }
        s.create = { [unowned self] k, replacing in
            steps.append("\(replacing ? "replace" : "make") \(k)")
            if fails.contains(k.raw) { throw KeyError("No space") }
            if k == .transport { keys.transport = .init(key: k) } else if !replacing { keys.signing.append(.init(key: k)) }
        }
        s.delete = { [unowned self] k in
            steps.append("delete \(k)")
            keys.signing.removeAll { $0.key == k }
            return true
        }
        s.confirmOwner = { [unowned self] _ in
            steps.append("owner")
            try await owner()
        }
        s.relays = { [unowned self] in relays }
        return KeyChanger(s)
    }

    func testTheFirstKeys() async {
        keys = PhoneKeys()
        var out = await changer().makeMissing()
        XCTAssertEqual(out, .made([.transport, .login, .git, .sshCA]))
        XCTAssertTrue(keys.isReady)
        // A key that the owner deleted does not come back.
        keys.signing.removeAll { $0.key == .git }
        out = await changer().makeMissing()
        XCTAssertEqual(out, .made([]))
        keys = PhoneKeys()
        fails = ["transport"]
        out = await changer().makeMissing()
        XCTAssertEqual(out, .failed(CardText.Keys.notMade("No space.")))
    }

    func testADeleteNeedsTheNameAndTheOwner() async {
        let c = changer()
        for typed in ["", "login", "Git", "git-"] {
            let out = await c.delete(.git, typed: typed)
            XCTAssertEqual(out, .refused("Type git to delete it"))
        }
        XCTAssertEqual(steps, [])
        owner = { throw KeyError("Canceled.", canceled: true) }
        var out = await c.delete(.git, typed: "git")
        XCTAssertEqual(out, .canceled)
        owner = { throw KeyError("broken") }
        out = await c.delete(.git, typed: "git")
        XCTAssertEqual(out, .failed(CardText.Keys.ownerCheckFailed))
        XCTAssertEqual(steps, ["owner", "owner"])
        XCTAssertEqual(keys.signing.count, 3)
        owner = {}
        out = await c.delete(.git, typed: " git\n")
        XCTAssertEqual(out, .deleted)
        XCTAssertTrue(out.changedKeys)
        XCTAssertEqual(keys.signing.map(\.key), [.login, .sshCA])
        out = await c.delete(.transport, typed: "transport")
        guard case .refused = out else { return XCTFail("the connection key") }
    }

    /// The other keys can go while Face ID is on the screen.
    func testTheLastKeyIsCheckedAgainAfterFaceID() async {
        owner = { [unowned self] in keys.signing.removeAll { $0.key != .git } }
        let out = await changer().delete(.git, typed: "git")
        guard case .refused(let why) = out else { return XCTFail("\(out)") }
        XCTAssertTrue(why.hasPrefix("This is your last key"))
        XCTAssertEqual(keys.signing.map(\.key), [.git])
    }

    func testReplaceAll() async {
        let c = changer()
        var out = await c.replaceAll(typed: "yes")
        XCTAssertEqual(out, .refused("Type replace to go on"))
        owner = { throw KeyError("Canceled.", canceled: true) }
        out = await c.replaceAll(typed: "replace")
        XCTAssertEqual(out, .canceled)
        XCTAssertEqual(steps, ["owner"], "no key was touched")

        owner = {}
        steps = []
        fails = ["git"]
        out = await c.replaceAll(typed: "Replace")
        XCTAssertEqual(steps, ["owner", "replace login", "replace git", "replace ssh-ca"])
        guard case .replaced(let r) = out else { return XCTFail("\(out)") }
        XCTAssertEqual(r.replaced, ["login", "ssh-ca"])
        XCTAssertEqual(r.words.sentence, "login and ssh-ca replaced. git was not: No space. The old git still works.")
        XCTAssertTrue(out.changedKeys)

        // Only the one that failed. It was dead before, so nothing says that it works.
        steps = []
        keys.signing[1].isDead = true
        out = await c.replaceAll(only: r.failed.map(\.key), typed: "replace")
        XCTAssertEqual(steps, ["owner", "replace git"])
        guard case .replaced(let again) = out else { return XCTFail("\(out)") }
        XCTAssertEqual(again.words.sentence, "git was not: No space.")
        XCTAssertFalse(out.changedKeys)
        fails = []
        out = await c.replaceAll(only: r.failed.map(\.key), typed: "replace")
        XCTAssertEqual(out, .replaced(.init(replaced: ["git"])))
    }

    func testOneChangeAtATime() async {
        let c = changer()
        var inner: KeyChanger.Outcome?
        owner = { inner = await c.make(kind: .login, label: "work") }
        _ = await c.replaceAll(typed: "replace")
        XCTAssertEqual(inner, .failed(CardText.Keys.anotherChange))
        let out = await c.make(kind: .login, label: "work")
        XCTAssertEqual(out, .made([PhoneKey(name: "login-work")!]))
        let same = await c.make(kind: .login, label: "work")
        XCTAssertEqual(same, .refused("You already have a key named login-work."))
    }

    /// The first record of a key says nothing about now, and shows the next change.
    func testKeysWithNoRecord() {
        defer { Biometry.read = { Biometry.state(of: .init()) } }
        Biometry.read = { nil }
        Store.startKeyStates(["login"])
        Biometry.read = { "a" }
        Store.startKeyStates(["login"])
        XCTAssertEqual(Store.deadKeys(["login"]), [])
        Biometry.read = { "b" }
        Store.startKeyStates(["login", "git"])
        XCTAssertEqual(Store.deadKeys(["login", "git"]), ["login"], "a new look does not make a dead key good")
    }
}
