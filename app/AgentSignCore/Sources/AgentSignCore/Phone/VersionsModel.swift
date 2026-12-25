import Foundation

/// The page `Versions`.
public struct VersionsModel: Equatable {
    public struct Step: Equatable {
        public var title: String
        public var text: String
        public var button: HomeStatus.Button?
    }

    public struct Part: Equatable, Identifiable {
        public var id: String
        public var name: String
        /// As the relay reports it. Nil: it never did.
        public var version: Claim?
        public var tone: Tone
        public var second: String?
        /// The version with its commit, for the clipboard.
        public var whole: String?
    }

    /// Everything here is what the relays report.
    public struct Device: Equatable, Identifiable {
        public var id: String
        public var name: Claim
        public var version: Claim?
        public var second: String?
        public var whole: String?
    }

    /// The name of the state, for samples and tests.
    public var id: String
    /// The version of this app with its commit, for the clipboard.
    public var whole: String
    /// `plain`: no mark.
    public var first: StateLine
    public var facts: [FactLine]
    public var button: HomeStatus.Button?
    /// Under the first group.
    public var footer: String?
    public var stepsTitle: String?
    public var steps: [Step]
    /// Under the steps.
    public var stepsFooter: String?
    public var relays: [Part]
    /// The other devices that the relays name.
    public var devices: [Device]

    public init(_ home: HomeSnapshot) {
        let mine = VersionText.clean(home.app.version), life = home.app
        let statuses = home.relays.compactMap(\.status), newest = VersionText.newest(statuses)
        let newer = home.relays.first { $0.trouble == .relayIsNewer }?.relay.name
        let isOlder = newest.map { VersionText.isOlder(life.version, than: $0) } ?? false
        let store = life.channel == .appstore ? "the App Store" : "TestFlight"
        let open = life.channel == .appstore ? HomeStatus.Button(title: "Open the App Store", action: .openAppStore)
            : HomeStatus.Button(title: "Open TestFlight", action: .openTestFlight)

        let base = life.channel == .xcode ? "detail.version" : "detail.version.\(life.channel.rawValue)"
        id = base + (newer != nil ? ".required" : statuses.isEmpty ? ".norelay" : isOlder ? ".older" : "")
        whole = VersionText.whole(life.version)
        facts = []
        steps = []
        let title = "Agent Sign \(mine)"
        if let newer {
            first = StateLine(.notice, "Update this app", "\(newer) runs a newer Agent Sign. This app cannot answer its requests.")
            facts = [FactLine("Installed", mine)]
            if life.channel == .xcode {
                stepsTitle = "Your Mac updates this app"
                steps = [Step(title: "Unlock this iPhone", text: "Connect it with the cable, or use the same Wi-Fi as your Mac."),
                         Step(title: "On the Mac, open Updates", text: "In Agent Sign Desk, click “Update everything”."),
                         Step(title: "Open this app again", text: "It closes for a moment when the new one arrives.")]
                stepsFooter = "Until then, answer requests from \(newer) on your Mac."
            } else {
                stepsTitle = "Update with \(store)"
                steps = [Step(title: open.title, text: "Tap Update beside Agent Sign.", button: open),
                         Step(title: "Open this app again", text: "Your keys and relays stay.")]
                stepsFooter = "Until the update is there, answer requests from \(newer) on another device. Do not delete the app: that can delete your keys and pairings."
            }
        } else {
            if statuses.isEmpty { first = StateLine(.plain, title, "No relay has answered yet") }
            else if isOlder, let newest { first = StateLine(.gray, title, "Your relays are on \(VersionText.clean(newest))") }
            else { first = StateLine(.ok, title, "The same version as your relays") }
            switch life.channel {
            case .xcode:
                if let ends = life.ends { facts = [FactLine("Opens until", home.time.date(ends))] }
                footer = statuses.isEmpty ? "Your Mac updates this app."
                    : isOlder ? "Your Mac updates this app when a release changes it. Keep the iPhone unlocked, on the cable or on the same Wi-Fi as the Mac. The app closes for a moment."
                    : "Your Mac updates this app. There is nothing to do here."
            case .testflight, .appstore:
                facts = [FactLine("Comes from", life.channel == .appstore ? "App Store" : "TestFlight")]
                if life.channel == .testflight, let ends = life.ends { facts.append(FactLine("Opens until about", home.time.date(ends))) }
                if isOlder {
                    button = open
                    footer = "Open \(store) and tap Update. No update there yet? Look again later. Until then, this version works."
                } else {
                    footer = life.channel == .appstore ? "The App Store updates this app." : "TestFlight updates this app. Each test version opens for 90 days."
                }
            }
        }

        relays = home.relays.map { r in
            guard let s = r.status else { return Part(id: r.id, name: r.relay.name, version: nil, tone: r.isChecked ? .gray : .busy, second: home.lastAnswer(r)) }
            if r.trouble != nil, r.trouble != .relayIsNewer {
                return Part(id: r.id, name: r.relay.name, version: VersionText.claim(s.version), tone: .gray, second: home.lastAnswer(r), whole: VersionText.whole(s.version))
            }
            let (tone, text) = VersionText.relay(s, newest: newest, others: statuses)
            return Part(id: r.id, name: r.relay.name, version: VersionText.claim(s.version), tone: tone, second: tone == .ok ? nil : text, whole: VersionText.whole(s.version))
        }

        // One device can be on several relays. The latest call says the most.
        var seen: [String: RelayStatus.Device] = [:]
        for r in home.relays {
            for d in r.status?.devices ?? [] where d.device != r.relay.device ?? home.deviceName {
                if let old = seen[d.device], old.seen ?? 0 >= d.seen ?? 0 { continue }
                seen[d.device] = d
            }
        }
        devices = seen.values.compactMap { d in
            guard let name = Claim(d.device, max: RelayClaims.maxName) else { return nil }
            let at = d.seen.map { "Seen \(home.time.moment(Date(timeIntervalSince1970: TimeInterval($0))))" }
            return Device(id: d.device, name: name, version: d.version.flatMap(VersionText.claim), second: at, whole: d.version.map(VersionText.whole))
        }.sorted { ($0.name.text, $0.id) < ($1.name.text, $1.id) }
    }
}
