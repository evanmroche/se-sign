import Foundation

/// The top of the home screen: one state, one text, and what to do about it.
public struct HomeStatus: Equatable {
    /// What a button of the status does.
    public enum Action: Equatable {
        case replaceKeys, makeKeys, showKey(String)
        /// The keys that were not replaced the last time.
        case replaceAgain([PhoneKey])
        case pair, tryDemo
        case updateHelp, openTestFlight, openAppStore
        case allowNotifications, openSettings
        case tryAgain
        case sendAddress(rk: String), sendKeys(rk: String)
        case showVersions
        /// The page of a relay, or the list of them.
        case showRelay(rk: String?)
    }

    public struct Button: Equatable {
        public var title: String
        public var action: Action

        public init(title: String, action: Action) {
            self.title = title
            self.action = action
        }
    }

    /// The name of the state, for samples and tests.
    public var id: String
    /// `plain`: no mark.
    public var tone: Tone
    public var title: String
    public var text: String?
    public var buttons: [Button]

    init(_ id: String, _ tone: Tone, _ title: String, _ text: String? = nil, _ buttons: Button...) {
        self.id = id
        self.tone = tone
        self.title = title
        self.text = text
        self.buttons = buttons
    }
}

extension HomeSnapshot {
    /// Shorter than this, Agent Sign repairs it by itself, and only the page of the relay says it.
    static let repairTime: TimeInterval = 10 * 60
    static let day: TimeInterval = 24 * 3600

    /// "Ann's iPhone, 2 relays".
    public var statusLine: String {
        let n = relays.count, good = relays.filter { $0.trouble == nil }.count
        let count = n == 0 ? "no relays" : good < n ? "\(good) of \(n) relay\(n == 1 ? "" : "s")" : "\(n) relay\(n == 1 ? "" : "s")"
        return "\(ShownText.oneLine(deviceName)), \(count)"
    }

    /// The first state that fits. Only the relays that are paired now count.
    public var status: HomeStatus {
        keyStatus ?? relayStatus ?? noticeStatus ?? awayStatus ?? repairStatus ?? lifeStatus ?? workStatus
    }

    private func button(_ title: String, _ action: HomeStatus.Action) -> HomeStatus.Button { .init(title: title, action: action) }

    private var keyStatus: HomeStatus? {
        switch keyReading {
        case .done: break
        case .notYet: return HomeStatus("home.checking", .busy, "Checking")
        case .failed:
            let why = CardText.Keys.cannotRead(words)
            return HomeStatus("home.keysunread", why.tone, why.fact, why.sentence, button("Try again", .tryAgain))
        }
        if keys.signing.contains(where: { $0.state == .dead }) {
            return HomeStatus("home.deadkeys", .danger, "Your keys no longer work",
                              "\(words.biometry.rawValue) was set up again on this iPhone, so iOS turned off the old keys. Make new keys, then install their public keys on your servers and GitHub.",
                              button("Replace keys…", .replaceKeys))
        }
        if let e = (keys.signing + [keys.transport].compactMap { $0 }).first(where: { $0.state == .unsafe }) {
            // The owner cannot delete this one, and it has no page.
            if e.key == .transport {
                return HomeStatus("home.unsafekey", .danger, "A key is not protected", "The connection key can be copied out of this iPhone.")
            }
            let fault = e.protection?.leaves == false ? "does not need \(words.biometry.rawValue)" : "can be copied out of this iPhone"
            return HomeStatus("home.unsafekey", .danger, "A key is not protected", "The \(e.key.label) \(fault). Delete it and make a new one.",
                              button("Show the key", .showKey(e.key.raw)))
        }
        if !keys.isReady {
            return HomeStatus(keys.signing.isEmpty ? "home.nokeys" : "home.keymissing", .danger, "A key is missing", "This iPhone cannot sign without it.",
                              button("Make the missing keys", .makeKeys))
        }
        return nil
    }

    private var relayStatus: HomeStatus? {
        if relays.isEmpty {
            return HomeStatus("home.norelay", .gray, "Pair a relay", "Your keys are ready. A relay sends requests to this iPhone.",
                              button("Pair a relay…", .pair), button("Try the demo", .tryDemo))
        }
        if let r = relays.first(where: { $0.trouble == .unpaired })?.relay.name {
            return HomeStatus("home.unpaired", .danger, "Pair \(r) again",
                              "\(r) no longer knows this iPhone. It was removed there, or the clock of one of them is wrong.", button("Pair again…", .pair))
        }
        if let r = relays.first(where: { $0.trouble == .relayIsNewer })?.relay.name {
            let text = "\(r) runs a newer Agent Sign. This app cannot answer its requests."
            switch app.channel {
            case .xcode: return HomeStatus("home.updateapp", .notice, "Update this app", "\(text) Your Mac updates this app.", button("Show how", .updateHelp))
            case .testflight:
                return HomeStatus("home.updateapp.testflight", .notice, "Update this app", "\(text) Open TestFlight and tap Update.",
                                  button("Open TestFlight", .openTestFlight))
            case .appstore:
                return HomeStatus("home.updateapp.appstore", .notice, "Update this app", "\(text) Open the App Store and tap Update.",
                                  button("Open the App Store", .openAppStore))
            }
        }
        return nil
    }

    /// Only when the owner wants a banner from one relay or more.
    private var noticeStatus: HomeStatus? {
        guard let notices, relays.contains(where: { $0.banners.isWanted }) else { return nil }
        let off = "Agent Sign cannot tell you about a request. You see it only here, while the app is open."
        let settings = button("Turn on in Settings", .openSettings)
        switch notices.permission {
        case .notAsked: return HomeStatus("home.pushoff.new", .notice, "Notifications are off", off, button("Allow notifications", .allowNotifications))
        case .denied: return HomeStatus("home.pushoff.denied", .notice, "Notifications are off", off, settings)
        case .allowed: break
        }
        if !notices.banners { return HomeStatus("home.bannersoff", .notice, "Banners are off", "Requests only show in Notification Center.", settings) }
        if !notices.timeSensitive {
            return HomeStatus("home.timesensitive", .notice, "Banners can be late",
                              "Time Sensitive is off for Agent Sign. A Focus can hide a request until it is too late.", settings)
        }
        return nil
    }

    private var awayStatus: HomeStatus? {
        let again = button("Try again", .tryAgain)
        if relays.count > 1, relays.allSatisfy(\.isAway) {
            return HomeStatus("home.alloffline", .notice, "Cannot reach your relays", "Is Tailscale or the VPN on?", again)
        }
        // A relay that answers something wrong comes before one that is only away.
        guard let r = relays.first(where: { $0.trouble != nil && !$0.isAway }) ?? relays.first(where: \.isAway), let t = r.trouble else { return nil }
        let name = r.relay.name
        if r.isAway {
            return HomeStatus("home.oneoffline", .notice, "Cannot reach \(name)", "Is Tailscale or the VPN on? Is \(name) awake?", again)
        }
        let why = CardText.trouble(t, relay: name, .iPhone)
        return HomeStatus("home.oneoffline", why.tone, "Cannot reach \(name)", why.fact, again)
    }

    private var repairStatus: HomeStatus? {
        func lasts(_ since: Date?) -> Bool { since.map { time.now.timeIntervalSince($0) >= Self.repairTime } ?? false }
        if let r = relays.first(where: { $0.banners == .noAddress && lasts($0.addressMissing) }) {
            return HomeStatus("home.tokennotsent", .notice, "Banners cannot arrive",
                              "\(r.relay.name) does not have this iPhone’s push address yet. Agent Sign sends it again.",
                              button("Send now", .sendAddress(rk: r.id)))
        }
        if let r = relays.first(where: { $0.relay.keysStale == true && lasts($0.keysMissing) }) {
            // The relay's own reason, when it gave one: another try alone may not help.
            let why = r.keyFault.map { $0.trouble(relay: r.relay.name) }.flatMap { $0.isNoAnswer ? nil : CardText.trouble($0, relay: r.relay.name, .iPhone).fact }
            return HomeStatus("home.keysstale", .notice, "\(r.relay.name) has an old key list", why ?? "Agent Sign sends it again.",
                              button("Send now", .sendKeys(rk: r.id)))
        }
        return nil
    }

    private var lifeStatus: HomeStatus? {
        guard let ends = app.ends else { return nil }
        let left = ends.timeIntervalSince(time.now)
        switch app.channel {
        case .testflight where left <= 14 * Self.day:
            return HomeStatus("home.testends", .notice, "Opens until about \(time.date(ends))",
                              "Apple stops a test version after 90 days. Install the newest one from TestFlight. Do not delete the app.",
                              button("Open TestFlight", .openTestFlight))
        // A free account gets 7 days, so the first half of the time is normal.
        case .xcode where left <= 7 * Self.day && (app.began.map { left < ends.timeIntervalSince($0) / 2 } ?? true):
            return HomeStatus("home.profile", .notice, "Opens only until \(time.date(ends))",
                              "Apple limits how long an installed copy opens. Your Mac installs a fresh one when this iPhone is unlocked near it.",
                              button("Show versions", .showVersions))
        default: return nil
        }
    }

    private var workStatus: HomeStatus {
        let open = waiting.filter { $0.end == nil }.count
        if open > 0 { return HomeStatus(open == 1 ? "home.waiting1" : "home.waiting3", .plain, open == 1 ? "1 request waits" : "\(open) requests wait") }
        if !relays.contains(where: { $0.banners.isWanted }) {
            let none = relays.allSatisfy { $0.banners == .notPossible }
            return HomeStatus("home.nobanners", .gray, "Ready while open",
                              "\(none ? "No relay can send banners to this iPhone." : "Banners are off for all relays.") Keep this app open while your agent works.",
                              button("Show why", .showRelay(rk: relays.count == 1 ? relays[0].id : nil)))
        }
        if relays.contains(where: { !$0.isChecked }) { return HomeStatus("home.checking", .busy, "Checking") }
        return HomeStatus("home.ready", .ok, "Ready")
    }
}
