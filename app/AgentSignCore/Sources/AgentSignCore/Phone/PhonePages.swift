import Foundation

/// A row with a mark: what it is about, and its state.
public struct StateLine: Equatable {
    public var tone: Tone
    public var title: String
    public var text: String?

    public init(_ tone: Tone, _ title: String, _ text: String? = nil) {
        self.tone = tone
        self.title = title
        self.text = text
    }
}

/// A row with a label and a value.
public struct FactLine: Equatable, Identifiable {
    public var label: String
    public var value: String
    public var mono: Bool
    /// A value that must not be so. It is red, with a mark.
    public var isBad: Bool
    public var id: String { label }

    public init(_ label: String, _ value: String, mono: Bool = false, isBad: Bool = false) {
        self.label = label
        self.value = value
        self.mono = mono
        self.isBad = isBad
    }
}

// MARK: One relay

public struct RelayPageModel: Equatable {
    /// What the page can offer beside its fixed rows.
    public enum BannerAction: Equatable { case turnOn, askToTurnOff, sendAddress, openSettings }

    public var rk: String
    public var name: String
    public var connection: StateLine
    public var keyList: StateLine
    public var banners: StateLine
    public var bannerAction: BannerAction?
    /// Under the row `Banners`.
    public var bannerFooter: String?
    /// Nil: the relay never answered.
    public var version: StateLine?
    /// The row `Banners` opens a page.
    public var hasBannerPage: Bool
    /// True with `Try again` and the footer.
    public var hasTrouble: Bool
    public var facts: [FactLine]
    public var requestsToday: Int

    public var footer: String? {
        hasTrouble ? "Check that Tailscale or the VPN is on, and that \(name) is awake." : nil
    }
    public var requestsTitle: String { "All requests from \(name)" }

    /// `requestsToday`: the requests of this relay in the history of today.
    public init(_ r: RelayState, in home: HomeSnapshot, requestsToday: Int = 0) {
        let relay = r.relay, name = relay.name, time = home.time
        rk = relay.rk
        self.name = name
        self.requestsToday = requestsToday
        hasTrouble = r.trouble != nil
        hasBannerPage = r.banners == .failing
        if let t = r.trouble {
            let why = CardText.trouble(t, relay: name, .iPhone)
            connection = StateLine(why.tone, "Cannot reach", "\(home.lastAnswer(r)). \(why.fact)")
        } else if !r.isChecked {
            connection = StateLine(.busy, "Checking")
        } else {
            connection = StateLine(.ok, "Connected", r.lastAnswer.map { "Last answer \(Self.ago($0, time.now)) ago" })
        }
        if relay.keysStale != true {
            keyList = StateLine(.ok, "Key list", "Up to date")
        } else if let new = r.unsentKeys, new.count == 1 {
            keyList = StateLine(.notice, "Key list", "Not sent: the \(new[0]) key is new")
        } else {
            keyList = StateLine(.notice, "Key list", "Not sent")
        }
        (banners, bannerAction, bannerFooter) = Self.banners(r, home.notices)
        version = Self.version(r, in: home)
        facts = [FactLine("Address", Self.address(relay.url)), FactLine("Relay ID", relay.rk, mono: true)]
        if let d = relay.device { facts.append(FactLine("This iPhone is", ShownText.oneLine(d))) }
        facts.append(FactLine("Paired", time.date(relay.paired)))
        if let f = r.fault { facts.append(FactLine("Technical reason", ShownText.oneLine(f.text), mono: true)) }
    }

    /// Every relay has https, so only the name and an odd port say something.
    static func address(_ u: URL) -> String { (u.host ?? u.absoluteString) + (u.port.map { ":\($0)" } ?? "") }

    /// The page behind a banner that did not go out. The relay does not tell this iPhone why.
    public static func failingHelp(_ name: String) -> [HelpStep] {
        [HelpStep("On \(name), read the reason", "It says why the last banner did not go out, and what to do.", .init("sudo agent-sign health")),
         HelpStep("Send the push address again", "Apple can refuse an old one.")]
    }

    static func ago(_ d: Date, _ now: Date) -> String {
        let s = max(0, Int(now.timeIntervalSince(d)))
        // The number stays with its unit.
        return s < 60 ? "\(s)\u{00A0}s" : s < 3600 ? "\(s / 60)\u{00A0}min" : "\(s / 3600)\u{00A0}h"
    }

    private static func banners(_ r: RelayState, _ notices: NoticeSettings?) -> (StateLine, BannerAction?, String?) {
        let name = r.relay.name, title = "Banners", here = "Requests still show in this app."
        if r.banners.isWanted, let p = notices?.permission, p != .allowed {
            return (StateLine(.notice, title, "Notifications are off on this iPhone"), .openSettings, nil)
        }
        switch r.banners {
        case .on: return (StateLine(.ok, title, "On, sent by \(name)"), .askToTurnOff, nil)
        case .off, .notAsked: return (StateLine(.gray, title, "Off"), .turnOn, "You see requests from \(name) only while this app is open.")
        case .notPossible:
            return (StateLine(.gray, title, "Not possible"), nil,
                    "Keep the app open while your agent works.")
        case .noAddress: return (StateLine(.notice, "\(name) does not have this iPhone’s push address", "Agent Sign sends it again."), .sendAddress, nil)
        case .failing: return (StateLine(.notice, "The last banner did not go out", here), .askToTurnOff, nil)
        }
    }

    private static func version(_ r: RelayState, in home: HomeSnapshot) -> StateLine? {
        guard let s = r.status else { return nil }
        let title = "Version \(VersionText.clean(s.version))"
        // The last thing that a relay said about its update is old when it does not answer.
        if r.trouble != nil, r.trouble != .relayIsNewer { return StateLine(.gray, title, home.lastAnswer(r)) }
        let (tone, text) = VersionText.relay(s, newest: VersionText.newest(home.relays.compactMap(\.status)), others: home.relays.compactMap(\.status))
        return StateLine(tone, title, text)
    }

    // MARK: Questions

    public static func removeQuestion(_ name: String) -> Words {
        Words(.plain, "Remove \(name)?",
              "\(name) can no longer ask this iPhone for signatures. To use it again, you pair it again on the server.")
    }
    public static let removeAllQuestion = Words(.plain, "Remove this iPhone from all relays?",
        "No relay can ask this iPhone any more. Your keys stay. Remember to remove their public keys from your servers and GitHub.")
    public static func bannersOffQuestion(_ name: String) -> Words {
        Words(.plain, "Turn off banners from \(name)?", "Requests still show while this app is open.")
    }

    /// What is left to do after a removal. Nil: nothing.
    public static func result(_ r: PhoneEngine.Removal, relay name: String) -> Words? {
        switch r {
        case .removed: return nil
        case .notSaved: return CardText.trouble(.removedNotSaved, relay: name, .iPhone)
        case .finishOnServer(let command):
            return Words(.notice, "Finish on the server",
                         "\(name) did not answer, so it still has this iPhone on its list. Run this on \(name):", command: command)
        }
    }
}

// MARK: One key

public struct KeyPageModel: Equatable {
    public var name: String
    public var title: String
    public var state: StateLine
    /// `Replace…`: the key does not work.
    public var canReplace: Bool
    /// `Make the missing keys`.
    public var canMake: Bool
    /// The authorized_keys line. Nil: there is no key.
    public var publicKey: String?
    public var fingerprint: String?
    public var footer: String
    public var protection: [FactLine]
    /// Why the key cannot be deleted. Nil: it can.
    public var deleteRefusal: String?

    public init(_ e: PhoneKeys.Entry, publicKey: String?, fingerprint: String?, home: HomeSnapshot) {
        name = e.key.raw
        title = e.key.label
        self.publicKey = publicKey
        self.fingerprint = fingerprint
        canReplace = e.state == .dead || e.state == .unsafe
        canMake = e.state == .missing
        deleteRefusal = KeyRules.deleteRefusal(e.key, signing: home.keys.signing.map(\.key.raw), relays: home.relays.map(\.relay.name))
        switch e.state {
        case .works: state = StateLine(.ok, "Works")
        case .dead: state = StateLine(.danger, "Does not work", "Face ID was set up again.")
        case .missing: state = StateLine(.danger, "Missing", "This iPhone cannot sign without it.")
        case .unsafe: state = StateLine(.danger, "Not protected", e.protection?.leaves == true ? "Somebody can copy this key out of this iPhone. Make a new one."
                : "This key signs with no question. Make a new one.")
        }
        switch e.key.kind {
        case .git?: footer = "Add it to GitHub as a signing key, and to allowed_signers where you check commits."
        case .sshCA?: footer = "Add it on each server as a cert-authority line. See Set up a server."
        case .login?, nil: footer = "Add it to ~/.ssh/authorized_keys on each server."
        }
        protection = [FactLine("Name", e.key.raw, mono: true)]
        guard let p = e.protection else { return }
        protection += [
            FactLine("Stored in", p.inEnclave ? "Secure Enclave" : "Not in the Secure Enclave", isBad: !p.inEnclave),
            FactLine("Can be copied out", p.canBeCopied ? "Yes" : "No", isBad: p.canBeCopied),
        ]
        switch p.needs {
        case .faceNow?: protection.append(FactLine("Needs", "Face ID, set up as it is now"))
        case .anyFace?: protection.append(FactLine("Needs", "Face ID"))
        case .nothing?: protection.append(FactLine("Needs", "Nothing", isBad: true))
        case nil: break
        }
        protection.append(FactLine("iCloud and backup", p.canSync ? "Can sync" : "No", isBad: p.canSync))
        if let made = p.made { protection.append(FactLine("Made", home.time.date(made))) }
    }
}

// MARK: Trusted hosts

/// The list of trusted hosts. Keys with one name are one row.
public struct HostsModel: Equatable {
    public struct Row: Equatable, Identifiable {
        public var name: String
        public var second: String
        public var fingerprints: [String]
        public var id: String { name }
    }

    public var rows: [Row]

    public static let footer = "Agent Sign shows these names on login requests. A login to any other host is marked as unknown."
    public static let empty = Words(.plain, "No trusted hosts", "When a login goes to a new host, you can trust its key from the request.")

    public init(_ hosts: TrustedHosts, time: TimeWords = TimeWords()) {
        rows = Dictionary(grouping: hosts.names, by: \.value).map { name, keys in
            let all = keys.map(\.key).sorted()
            return Row(name: name, second: all.count > 1 ? "\(all.count) keys" : Self.trusted(hosts.info[all[0]], time), fingerprints: all)
        }.sorted { ($0.name.lowercased(), $0.name) < ($1.name.lowercased(), $1.name) }
    }

    static func trusted(_ info: PinInfo?, _ time: TimeWords) -> String {
        let day = info?.trusted.map { "Trusted \(time.date($0))" } ?? "Trusted before this version"
        return info?.relay.map { "\(day), on a request from \($0)" } ?? day
    }
}

public struct HostPageModel: Equatable {
    public struct Key: Equatable, Identifiable {
        public var fingerprint: String
        public var text: String
        public var id: String { fingerprint }
    }

    public var name: String
    public var keys: [Key]

    public static let footer = Words(.plain, "To check a key, run this on the server and compare:",
                                     command: "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub")

    public init(_ row: HostsModel.Row, _ hosts: TrustedHosts, time: TimeWords = TimeWords()) {
        name = row.name
        keys = row.fingerprints.map { fp in
            Key(fingerprint: fp, text: HostsModel.trusted(hosts.info[fp], time))
        }
    }

    public var removeQuestion: Words { Words(.plain, "Remove \(name)?", "The next login to it shows as an unknown host.") }
}

// MARK: Settings

public struct SettingsModel: Equatable {
    /// Nil: not known yet.
    public var notifications: Bool?
    public var timeSensitive: Bool?
    public var deviceName: String
    public var connectionKey: StateLine
    public var version: String
    public var canReplaceKeys: Bool
    public var hasRelays: Bool

    public static let nameFooter = "A change reaches a relay when you pair it again."

    public init(_ home: HomeSnapshot) {
        notifications = home.notices.map { $0.permission == .allowed }
        timeSensitive = home.notices.map { $0.permission == .allowed && $0.timeSensitive }
        deviceName = home.deviceName
        let trouble = HomeSnapshot.keyTrouble(home.keys.transport?.state ?? .missing)
        connectionKey = home.keyReading != .done ? StateLine(.busy, "Connection key", "Checking") : StateLine(trouble == nil ? .ok : .danger, "Connection key", trouble ?? "Works")
        version = VersionText.clean(home.app.version)
        canReplaceKeys = !home.keys.signing.isEmpty
        hasRelays = !home.relays.isEmpty
    }
}

#if canImport(SwiftUI)
extension StatusMark.Level {
    /// Nil: a plain text has no mark.
    public init?(_ tone: Tone) {
        switch tone {
        case .plain: return nil
        case .ok: self = .ok
        case .gray: self = .off
        case .busy: self = .checking
        case .notice: self = .notice
        case .danger: self = .danger
        }
    }
}
#endif
