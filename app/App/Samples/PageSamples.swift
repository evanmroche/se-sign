#if DEBUG && targetEnvironment(simulator)
import AgentSignCore
import SwiftUI
import UIKit

/// Invented data for the pages behind the home screen.
@MainActor
enum PageData {
    static let day: TimeInterval = 86400
    static let time = SampleHome.time
    static let list = ListTime(now: Sample.now, locale: Locale(identifier: "en_US"), timeZone: .gmt)

    /// It says its version, and knows a Mac.
    static func relay(_ name: String, version: String = "1.4.0", _ change: (inout RelayState) -> Void = { _ in }) -> RelayState {
        SampleHome.relay(name) { s in
            s.relay.device = "iPhone"
            s.status = RelayStatus(version: version, commit: version, update: .init(mode: "on", state: "idle"), devices: [
                .init(device: "iPhone", version: version, seen: Int(Sample.now.timeIntervalSince1970)),
                .init(device: "mac-desk", version: "1.4.0", seen: Int(Sample.now.timeIntervalSince1970) - 60),
            ])
            change(&s)
        }
    }

    static let buildID = SampleHome.relay().id, miniID = SampleHome.relay("mac-mini").id

    static func key(_ k: PhoneKey, _ change: (inout PhoneKeys.Entry) -> Void = { _ in }) -> PhoneKeys.Entry {
        var e = PhoneKeys.Entry(key: k, protection: KeyProtection(made: Sample.now - 3 * day))
        change(&e)
        return e
    }

    static func home(app: AppLife = AppLife(version: "1.4.0", ends: Sample.now + 68 * day), _ change: (inout HomeSnapshot) -> Void = { _ in }) -> HomeSnapshot {
        SampleHome.home { h in
            h.app = app
            h.relays = [relay("build-vm"), relay("mac-mini")]
            change(&h)
        }
    }

    static func line(_ k: PhoneKey) -> String { "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBExample \(k.comment)" }
    static let fingerprint = "SHA256:q3Zx8kP1mNw2vR7tYb5cL0dF4gH6jK9sA1eU3iO8pQc"

    // MARK: History

    /// `programs`: the first one first. `runs`: the command on the server.
    static func reported(_ programs: String..., runs: String? = nil, repo: String? = nil, host: String? = nil) -> [ClaimRow] {
        let origin = Origin(programs.compactMap { Claim($0) })
        return [Claim(runs).map { ClaimRow("Command", $0, mono: true) }, Claim(repo).map { ClaimRow("Repo", $0) }, ClaimRow.agent(origin),
                Claim(host).map { ClaimRow("Host", $0) }, ClaimRow.steps(origin)].compactMap { $0 }
    }

    static func entry(_ minutes: Double, _ act: String, _ result: HistoryEntry.Result, _ kind: RequestKind = .login, relay: String = "build-vm", reason: String? = nil,
                      checked: [CheckedRow] = [], claims: [ClaimRow]? = nil, unknown: String? = nil) -> HistoryEntry {
        let at = Sample.now - 60 * minutes, id = relay == "build-vm" ? buildID : miniID
        let review = Review(method: "login", status: .approvable, kindLabel: "", icon: "", verb: "", title: "", rows: [], body: [], unknownHostKey: nil, relayName: relay)
        let json = #"{"id":"r","relay":"","rk":"","state":"approved","created":0,"expires":0,"key":"login","public_key":"","data":""}"#
        var e = HistoryEntry(date: at, review, request: try! JSONDecoder().decode(SignRequest.self, from: Data(json.utf8)),
                             relay: Relay(name: relay, url: URL(string: "https://\(relay).example.com")!, key: id), result: result, asked: at, words: .iPhone)
        guard case .request(var r) = e.content else { return e }
        (r.act, r.kind, r.reason, r.checked, r.unknownHostKey, r.rk) = (act, kind, reason, checked, unknown, id)
        r.granted = kind == .access ? 3600 : nil
        r.checkedTitle = CardText.checkedTitle(kind, .iPhone)
        r.claims = claims ?? (kind == .commit ? reported("zsh", "claude", "bash", "git", repo: "github.com/example/widgets")
            : reported("zsh", "claude", "bash", "ssh", runs: "systemctl restart nginx"))
        r.from = CheckedRow("From", "ops on \(relay)")
        e.content = .request(r)
        return e
    }

    static let hostKey = "SHA256:Zm3v8Kq1rT5yUeWx0aBcDfGhJkLmNpQsTuVwXyZ2469"
    static let unknownHost = entry(21, "Log in to an unknown host as root", .denied, checked: [CheckedRow("User", "root"), CheckedRow("Host key", hostKey, mono: true)],
                                   claims: reported("zsh", "claude", "bash", "ssh", host: "db-02"), unknown: hostKey)
    static let access = entry(5, "Let build-vm log in to your servers", .approved, .access, checked: [CheckedRow("Where", "Each server that trusts your SSH access key")],
                              claims: reported("zsh", "claude", "bash", "agent-sign-unlo"))

    /// With the ID that git gives the signed commit.
    static let commit: HistoryEntry = {
        var e = entry(3, "Sign commit “Fix the pod timer drift”", .approved, .commit, checked: [
            CheckedRow("Changes", "2 files changed"), CheckedRow("Author", "Ada Lovelace <ada@example.com>"),
        ])
        guard case .request(var r) = e.content else { return e }
        r.signedID = "3f9c1e07ab52d64c8810f7e93b0a6d5c24e1f98b"
        e.content = .request(r)
        return e
    }()

    static let history = [
        entry(3, "Sign commit “Fix the pod timer drift”", .approved, .commit),
        entry(10, "Log in to web-01 as deploy", .approvedOn("mac-desk")),
        unknownHost,
        entry(44, "Git commit", .refused, .commit, relay: "mac-mini", reason: "Refused: the message does not match"),
        entry(60 * 15 + 39, "Let build-vm log in to your servers", .approved, .access),
        entry(60 * 16, "Sign tag “v1.3.9”", .expired, .tag),
        HistoryEntry(date: Sample.now - 60 * 1050, .event(.paired, "mac-mini")),
    ]

    static let many: [HistoryEntry] = (0..<500).map { i in
        let results: [HistoryEntry.Result] = [.approved, .approved, .denied, .expired, .approvedOn("mac-desk"), .notConfirmed]
        return entry(Double(i) * 37, i % 3 == 0 ? "Log in to web-\(i % 9) as deploy" : "Sign commit “Change number \(500 - i)”", results[i % results.count], i % 3 == 0 ? .login : .commit)
    }

    static let old = history.prefix(2) + ["12 Jan 09:14:02 Approved login: deploy@web-01 (build-vm)", "12 Jan 08:51:40 Denied git: Remove the old deploy script (build-vm)",
                                          "11 Jan 17:20:09 Paired build-vm"].map { HistoryEntry(date: Sample.now, .oldLine($0)) }

    static let hosts: TrustedHosts = {
        var h = TrustedHosts(names: ["SHA256:pQ7mX2vB8nC4kL1jH6gFdSaZxW3eR5tY7uI9oP0qA2s": "web-01"])
        h.trust(hostKey, as: "web-01", relay: "build-vm", at: Sample.now - 3 * day)
        h.trust("SHA256:b1", as: "backup", at: Sample.now - 12 * day)
        h.trust("SHA256:b2", as: "db-02", at: Sample.now - 60)
        h.trust("SHA256:b3", as: "gitlab.com", at: Sample.now - 3 * day)
        return h
    }()
    static var webHost: HostPageModel { HostPageModel(HostsModel(hosts, time: time).rows.first { $0.name == "web-01" }!, hosts, time: time) }
}

/// A page under another one, so that its way back shows.
struct SampleStack<Page: View>: View {
    let back: String
    @ViewBuilder let page: () -> Page
    @State private var path = [0]

    var body: some View {
        NavigationStack(path: $path) {
            Color.clear.navigationTitle(Text(verbatim: back))
                .navigationDestination(for: Int.self) { _ in page() }
                .navigationDestination(for: Route.self) { _ in Color.clear }
        }
        .tint(Theme.Ink.link)
    }
}

/// Scrolls a long list to its end.
struct ShowsEnd: ViewModifier {
    func body(content: Content) -> some View {
        content.onAppear {
            Task {
                for _ in 0..<8 {
                    try? await Task.sleep(for: .milliseconds(100))
                    for case let w as UIWindowScene in UIApplication.shared.connectedScenes { w.windows.forEach(scroll) }
                }
            }
        }
    }

    private func scroll(_ v: UIView) {
        if let s = v as? UICollectionView, case let end = s.contentSize.height - s.bounds.height + s.adjustedContentInset.bottom, end > -s.adjustedContentInset.top {
            s.setContentOffset(CGPoint(x: 0, y: end), animated: false)
        }
        v.subviews.forEach(scroll)
    }
}

/// A sheet over an empty page.
struct SampleSheet<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { Theme.background.ignoresSafeArea().sheet(isPresented: .constant(true), content: content) }
}

@MainActor private func page<V: View>(_ id: String, back: String = "Agent Sign", ends: [String] = [], @ViewBuilder _ view: @escaping @MainActor () -> V) -> Sample {
    Sample(id, ends: ends) { SampleStack(back: back, page: view) }
}

final class RelaySamples: SampleSet {
    override var samples: [Sample] {
        states + [
            page("detail.relay.remove") { RelayPage(page: self.model(), asks: .remove) { _ in } },
            Sample("detail.relay.finish", ends: ["unpair"]) {
                SampleSheet {
                    FitSheet("Remove build-vm") { NoticePage(words: RelayPageModel.result(.finishOnServer(command: DeviceName.unpairCommand("iPhone")), relay: "build-vm")!, button: nil, run: {}, close: {}) }
                }
            },
            page("detail.relay.end") { RelayPage(page: self.model()) { _ in }.modifier(ShowsEnd()) },
            page("detail.banners.failing.page", back: "build-vm") { FailingBannersPage(relay: "build-vm") {} },
            page("detail.relay.removing") { RelayPage(page: self.model(), isRemoving: true) { _ in } },
            page("detail.banners.change") { RelayPage(page: self.model(), asks: .bannersOff) { _ in } },
        ]
    }

    private var states: [Sample] {
        func fault(_ text: String, unreachable: Bool = false) -> RelayFault {
            var e = RelayError(text, status: unreachable ? nil : 502)
            e.unreachable = unreachable
            e.unsigned = !unreachable
            return RelayFault(e, at: Sample.now)
        }
        func old(_ u: RelayStatus.Update) -> (inout RelayState) -> Void {
            { $0.status = RelayStatus(version: "1.3.2", commit: "1.3.2", update: u) }
        }
        return [
            state("detail.relay") { _ in },
            state("detail.relay.off", ends: ["is awake."]) { r in
                r.fault = fault("HTTP 502, no relay signature")
                r.lastAnswer = Sample.now - 29 * 60
                r.relay.keysStale = true
                r.unsentKeys = ["git-work"]
            },
            state("detail.relay.behind", old(.init(mode: "on", state: "idle"))),
            state("detail.relay.updating", old(.init(mode: "on", state: "building", target: "1.4.0"))),
            state("detail.relay.updatesoff", ends: ["turn them on."], old(.init(mode: "off", state: "off"))),
            state("detail.relay.wentback", ends: ["1.3.2 is back."], old(.init(mode: "on", state: "failed", target: "1.4.0", error: "the relay did not stay up"))),
            state("detail.banners.on") { _ in },
            state("detail.banners.off", ends: ["app is open."]) { $0.banners = .off },
            state("detail.banners.none", ends: ["agent works."]) { $0.banners = .notPossible },
            state("detail.banners.noaddress") { $0.banners = .noAddress },
            state("detail.banners.failing") { $0.banners = .failing },
        ]
    }

    private func model(_ change: (inout RelayState) -> Void = { _ in }) -> RelayPageModel {
        let h = PageData.home { change(&$0.relays[0]) }
        return RelayPageModel(h.relays[0], in: h, requestsToday: 9)
    }

    private func state(_ id: String, ends: [String] = [], _ change: @escaping (inout RelayState) -> Void) -> Sample {
        page(id, ends: ends) { RelayPage(page: self.model(change)) { _ in } }
    }
}

final class KeyPageSamples: SampleSet {
    override var samples: [Sample] {
        let work = PhoneKey(name: "login-work")!
        return [
            key("detail.key", ends: ["check commits."]) { _ in },
            page("detail.key.end") {
                KeyPage(page: KeyPageModel(PageData.key(.git), publicKey: PageData.line(.git), fingerprint: PageData.fingerprint, home: PageData.home())) { _ in }.modifier(ShowsEnd())
            },
            key("detail.key.dead") { $0.isDead = true },
            key("detail.key.missing") { $0.protection = nil },
            key("detail.key.unsafe") { $0.protection = KeyProtection(inEnclave: false, canBeCopied: true, canSync: true, needs: .nothing, made: Sample.now - 3 * PageData.day) },
            newKey("sheet.newkey", "work", existing: ["login", "git"]),
            newKey("sheet.newkey.exists", "", existing: ["login", "git"]),
            newKey("sheet.newkey.invalid", "!!", existing: ["login", "git"]),
            newKey("sheet.newkey.full", "work", existing: (1...16).map { "login-\($0)" }),
            delete("sheet.deletekey", work),
            delete("sheet.deletekey.typed", work, typed: "login-work"),
            Sample("sheet.deletekey.lastkey", ends: ["make another key."]) {
                SampleSheet {
                    DeleteKeyForm(key: .login, relays: ["build-vm"], refusal: KeyRules.deleteRefusal(.login, signing: ["login"], relays: ["build-vm"])) { _ in nil } close: {}
                }
            },
            replace("sheet.replacekeys", nil),
            replace("sheet.replacekeys.part", .init(replaced: ["login", "ssh-ca"], failed: [.init(key: .git, reason: "the keychain is locked")])),
            replace("sheet.replacekeys.done", .init(replaced: ["login", "git", "ssh-ca"])),
        ]
    }

    private func key(_ id: String, ends: [String] = [], _ change: @escaping (inout PhoneKeys.Entry) -> Void) -> Sample {
        page(id, ends: ends) {
            let e = PageData.key(.git, change), exists = e.protection != nil
            KeyPage(page: KeyPageModel(e, publicKey: exists ? PageData.line(.git) : nil, fingerprint: exists ? PageData.fingerprint : nil, home: PageData.home())) { _ in }
        }
    }

    private func newKey(_ id: String, _ label: String, existing: [String]) -> Sample {
        Sample(id) {
            SampleSheet { FitSheet("New key") { KeyForm(label: label) { KeyRules.newName(kind: $0, label: $1, existing: existing) } make: { _, _ in nil } cancel: {} } }
        }
    }

    private func delete(_ id: String, _ k: PhoneKey, typed: String = "") -> Sample {
        Sample(id, ends: ["new key list."]) {
            SampleSheet { DeleteKeyForm(key: k, relays: ["build-vm", "mac-mini"], refusal: nil, typed: typed) { _ in nil } close: {} }
        }
    }

    private func replace(_ id: String, _ r: KeyRules.Replacement?) -> Sample {
        Sample(id) {
            SampleSheet {
                ReplaceKeysForm(count: 3, result: r, keys: (r?.replaced ?? []).compactMap { PhoneKey(name: $0) }.map { PublicKeyRow(name: $0.label, place: PublicKeyRow.place($0.kind), line: "") }) { _ in nil } tryAgain: {} close: {}
            }
        }
    }
}

final class HostSamples: SampleSet {
    override var samples: [Sample] {
        [
            page("detail.hosts", ends: ["web-01"]) { HostsPage(page: HostsModel(PageData.hosts, time: PageData.time)) },
            page("detail.hosts.empty", ends: ["from the request."]) { HostsPage(page: HostsModel(TrustedHosts())) },
            page("detail.host", back: "Trusted hosts") { HostPage(page: PageData.webHost, rename: {}, remove: {}) },
            Sample("detail.host.remove", ends: ["Remove both keys"]) { SampleSheet { RemoveHostForm(page: PageData.webHost) { _ in } cancel: {} } },
            Sample("detail.host.rename") {
                SampleSheet { RenameForm(name: "web-01", pins: ["SHA256:b2": "db-02"], typed: "web-1") { _ in nil } cancel: {} }
            },
        ]
    }
}

final class HistorySamples: SampleSet {
    override var samples: [Sample] {
        [
            history("detail.history", PageData.history),
            history("detail.history.empty", []),
            history("detail.history.500", PageData.many),
            history("detail.history.old", Array(PageData.old)),
            page("detail.history.entry", back: "History") {
                EntryPage(page: EntryPageModel(PageData.unknownHost, time: PageData.list)!, help: .history, details: "", trust: {})
            },
            page("detail.history.commit", back: "History") {
                EntryPage(page: EntryPageModel(PageData.commit, time: PageData.list)!, help: .history, details: "", trust: nil)
            },
            help("detail.unexpected", PageData.unknownHost),
            help("detail.unexpected.login", PageData.entry(10, "Log in to web-01 as deploy", .approved, checked: [CheckedRow("Host", "web-01")])),
            help("detail.unexpected.git", PageData.entry(3, "Sign commit “Fix the pod timer drift”", .approved, .commit)),
            help("detail.unexpected.access", PageData.access),
            page("detail.serversetup", back: "Settings") { ServerSetupPage(setup: ServerSetup()) },
            page("detail.serversetup.relay", back: "Set up a server") { ServerTopicPage(setup: ServerSetup(), topic: .relay) },
            page("detail.serversetup.keys", back: "Set up a server") { ServerTopicPage(setup: ServerSetup(), topic: .keys) },
            page("detail.serversetup.access", back: "Set up a server") { ServerTopicPage(setup: ServerSetup(), topic: .access) },
        ]
    }

    private func history(_ id: String, _ entries: [HistoryEntry]) -> Sample {
        page(id) { HistoryPage(page: HistoryPageModel(entries, time: PageData.list)) }
    }

    private func help(_ id: String, _ e: HistoryEntry) -> Sample {
        page(id, back: "Request") {
            UnexpectedPage(help: UnexpectedHelp(e.request, relay: "build-vm", rk: PageData.buildID),
                           count: RequestsToday(PageData.history, rk: PageData.buildID, now: Sample.now), details: "") {}
        }
    }
}

final class SettingsSamples: SampleSet {
    override var samples: [Sample] {
        let links = SettingsPage.Links(privacy: URL(string: "https://example.com/privacy"), support: URL(string: "https://example.com/support"))
        return [
            page("detail.settings") { SettingsPage(page: SettingsModel(PageData.home()), hasDemo: true, links: links) { _ in } },
            page("detail.about") { SettingsPage(page: SettingsModel(PageData.home()), hasDemo: true, links: links) { _ in }.modifier(ShowsEnd()) },
            page("detail.settings.removeall") { SettingsPage(page: SettingsModel(PageData.home()), hasDemo: true, links: links, asks: true) { _ in } },
            page("detail.settings.name", back: "Settings") { DeviceNamePage(name: "iPhone") { _ in nil } },
        ]
    }
}

final class VersionSamples: SampleSet {
    override var samples: [Sample] {
        let year = Sample.now + 333 * PageData.day, soon = Sample.now + 46 * PageData.day
        func newer(_ h: inout HomeSnapshot) { h.relays[0].status?.protocolNumber = 99; h.relays[1] = PageData.relay("mac-mini", version: "1.3.2") }
        return [
            version("detail.version", .xcode, ends: year),
            version("detail.version.older", .xcode, "1.3.2", ends: year) { h in
                h.relays.insert(PageData.relay("lab-vm", version: "1.3.2") { $0.status?.update = .init(mode: "off", state: "off") }, at: 1)
                h.relays[2].status = RelayStatus(version: "1.3.2", commit: "1.3.2", update: .init(mode: "on", state: "building", target: "1.4.0"))
            },
            version("detail.version.required", .xcode, "1.3.2", ends: year, newer),
            version("detail.version.norelay", .xcode, ends: year) { h in
                for i in h.relays.indices { (h.relays[i].status, h.relays[i].isChecked, h.relays[i].lastAnswer) = (nil, false, nil) }
            },
            version("detail.version.testflight", .testflight, ends: Sample.now + 68 * PageData.day),
            version("detail.version.testflight.older", .testflight, "1.3.2", ends: soon),
            version("detail.version.testflight.required", .testflight, "1.3.2", ends: soon, newer),
            Sample("detail.version.testflight.required.ax3") {
                SampleStack(back: "Settings") { self.view(.testflight, "1.3.2", soon, newer) }.dynamicTypeSize(.accessibility3)
            },
            version("detail.version.appstore", .appstore, "1.3.2", ends: nil),
            home("home.updateapp", .xcode, ends: year, newer),
            home("home.updateapp.testflight", .testflight, ends: soon, newer),
            home("home.updateapp.appstore", .appstore, ends: nil, newer),
            home("home.testends", .testflight, ends: Sample.now + 12 * PageData.day),
            Sample("home.testends.ax3") { self.homeView(.testflight, Sample.now + 12 * PageData.day).dynamicTypeSize(.accessibility3) },
            home("home.profile", .xcode, ends: Sample.now + 3 * PageData.day),
        ]
    }

    private func homeView(_ channel: AppLife.Channel, _ ends: Date?, _ change: (inout HomeSnapshot) -> Void = { _ in }) -> some View {
        NavigationStack { HomePage(home: PageData.home(app: AppLife(version: "1.3.2", channel: channel, ends: ends, began: Sample.now - 4 * PageData.day), change)) }
    }

    private func home(_ id: String, _ channel: AppLife.Channel, ends: Date?, _ change: @escaping (inout HomeSnapshot) -> Void = { _ in }) -> Sample {
        Sample(id) { self.homeView(channel, ends, change) }
    }

    private func view(_ channel: AppLife.Channel, _ v: String, _ ends: Date?, _ change: (inout HomeSnapshot) -> Void) -> VersionsPage {
        VersionsPage(page: VersionsModel(PageData.home(app: AppLife(version: v, channel: channel, ends: ends), change))) { _ in }
    }

    private func version(_ id: String, _ channel: AppLife.Channel, _ v: String = "1.4.0", ends: Date?, _ change: @escaping (inout HomeSnapshot) -> Void = { _ in }) -> Sample {
        page(id, back: "Settings") { self.view(channel, v, ends, change) }
    }
}
#endif
