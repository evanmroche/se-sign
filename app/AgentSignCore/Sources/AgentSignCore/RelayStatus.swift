import Foundation

/// The version of one part, as the wire has it (design: "Phone authentication"):
/// "1.4.0+<commit, 40 hex>", or "1.4.0+dev" for a build that is not from a known commit.
public struct ReleaseVersion: Equatable, Codable, Sendable {
    public var release: String
    /// The full commit. Nil for a dev build.
    public var commit: String?

    public init?(_ text: String) {
        let parts = text.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard text.utf8.count <= 80, parts.count == 2, !parts[0].isEmpty,
              parts[0].utf8.allSatisfy({ Self.alphanumeric($0) || $0 == 0x2e || $0 == 0x2d }) else { return nil }
        guard parts[1] == "dev" || (parts[1].utf8.count == 40 && parts[1].utf8.allSatisfy(Self.hex)) else { return nil }
        release = parts[0]
        commit = parts[1] == "dev" ? nil : parts[1]
    }

    public var text: String { "\(release)+\(commit ?? "dev")" }

    /// The version of the running app, from its Info.plist.
    public static var app: ReleaseVersion {
        let info = Bundle.main.infoDictionary ?? [:]
        guard info["AgentSignCommit"] == nil, let exe = Bundle.main.executableURL else { return ReleaseVersion(info: info) }
        return ReleaseVersion(info: Self.info(ofExecutable: exe) ?? info)
    }

    /// The Info.plist of the app that holds an executable, also when a link outside the app starts
    /// it, as the desk's command does. The main bundle is then the folder of the link.
    static func info(ofExecutable exe: URL) -> [String: Any]? {
        let contents = exe.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent()
        guard let d = try? Data(contentsOf: contents.appendingPathComponent("Info.plist")) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any]
    }

    init(info: [String: Any]) {
        let release = (info["AgentSignRelease"] ?? info["CFBundleShortVersionString"]) as? String ?? ""
        let commit = info["AgentSignCommit"] as? String ?? ""
        self = ReleaseVersion("\(release)+\(commit)") ?? ReleaseVersion("\(release)+dev") ?? ReleaseVersion("0.0.0+dev")!
    }

    /// Stored as its text.
    public init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        guard let v = ReleaseVersion(try c.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "not a release version")
        }
        self = v
    }

    public func encode(to e: Encoder) throws {
        var c = e.singleValueContainer()
        try c.encode(text)
    }

    private static func alphanumeric(_ b: UInt8) -> Bool {
        (0x30...0x39).contains(b) || (0x41...0x5a).contains(b) || (0x61...0x7a).contains(b)
    }
    private static func hex(_ b: UInt8) -> Bool { (0x30...0x39).contains(b) || (0x61...0x66).contains(b) }
}

/// What a relay says about itself, its updater, and its devices (design: "API"). It is for
/// display and planning only. All times are Unix seconds. A field that is missing or has another
/// form becomes empty, so a relay of another release can always be shown.
public struct RelayStatus: Decodable, Sendable, Equatable {
    public struct Update: Decodable, Sendable, Equatable {
        /// "off", "on", or "local" (the desk installs this relay). A newer relay may send others.
        public var mode: String
        /// "idle", "checking", "building", "waiting", "installing", "failed", or "not_release". A
        /// newer relay may send others.
        public var state: String
        /// The commit that the updater works on, or that failed.
        public var target: String?
        /// Why the last update failed.
        public var error: String?
        /// When the updater last checked for a release.
        public var checked: Int?

        enum CodingKeys: String, CodingKey { case mode, state, target, error, checked }

        public init(mode: String = "", state: String = "", target: String? = nil, error: String? = nil, checked: Int? = nil) {
            self.mode = mode
            self.state = state
            self.target = target
            self.error = error
            self.checked = checked
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            self.init(mode: c.text(.mode) ?? "", state: c.text(.state) ?? "", target: c.text(.target), error: c.text(.error),
                      checked: c.time(.checked))
        }
    }

    public struct Device: Decodable, Sendable, Equatable {
        /// The device's name on the relay.
        public var device: String
        /// The version that the device sent last, as `ReleaseVersion.text`. Nil: none yet.
        public var version: String?
        /// When the relay last took a call of the device.
        public var seen: Int?
        /// What the app says about itself: "xcode", "testflight", or "appstore", its build number, and
        /// when it stops working. Nil: an older app or relay, or no end.
        public var channel: String?
        public var build: String?
        public var ends: Int?

        enum CodingKeys: String, CodingKey { case device, version, seen, channel, build, ends }

        public init(device: String, version: String? = nil, seen: Int? = nil, channel: String? = nil, build: String? = nil, ends: Int? = nil) {
            self.device = device
            self.version = version
            self.seen = seen
            self.channel = channel
            self.build = build
            self.ends = ends
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            self.init(device: c.text(.device) ?? "", version: c.text(.version), seen: c.time(.seen),
                      channel: c.text(.channel), build: c.text(.build), ends: c.time(.ends))
        }
    }

    /// How the relay reaches the device that asks.
    public struct Push: Decodable, Sendable, Equatable {
        /// "direct", "gateway", or "off". A newer relay may send others.
        public var mode: String
        /// In the mode "direct": the bundle ID of the app that the relay can reach.
        public var topic: String?
        /// "ok", "no_address", "failing", or "off".
        public var state: String

        enum CodingKeys: String, CodingKey { case mode, topic, state }

        public init(mode: String, topic: String? = nil, state: String) {
            self.mode = mode
            self.topic = topic
            self.state = state
        }

        public init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            mode = c.text(.mode) ?? ""
            topic = c.text(.topic)
            state = c.text(.state) ?? ""
        }

        /// True when the relay itself sends banners to the app with this bundle ID.
        func direct(to app: String) -> Bool { mode == "direct" && topic == app }

        /// What to tell the owner after a pairing, or nil when banners work.
        public static func notice(_ p: Push?, relay: String, app: String) -> String? {
            guard let p else { return "Update \(relay). Until then, Apple sees its name and the ID of each request." }
            return p.direct(to: app) ? nil : "\(relay) cannot send banners to this copy of the app."
        }
    }

    public var version: String
    public var commit: String
    public var os: String
    /// When the relay started.
    public var started: Int?
    public var protocolNumber: Int
    public var update: Update
    public var devices: [Device]
    /// The open requests of every device on the relay. Nil: the relay did not say.
    public var pending: Int?
    /// Nil: an older relay, which sends pushes in the old form.
    public var push: Push?

    /// True when the relay speaks a newer protocol than this app: update this app.
    public var needsNewerApp: Bool { protocolNumber > RelayClient.protocolNumber }

    enum CodingKeys: String, CodingKey { case version, commit, os, started, protocolNumber = "protocol", update, devices, pending, push }

    public init(version: String, commit: String, os: String = "", started: Int? = nil,
                protocolNumber: Int = RelayClient.protocolNumber, update: Update = Update(), devices: [Device] = [],
                pending: Int? = nil, push: Push? = nil) {
        self.version = version
        self.commit = commit
        self.os = os
        self.started = started
        self.protocolNumber = protocolNumber
        self.update = update
        self.devices = devices
        self.pending = pending
        self.push = push
    }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        // The version is what makes an answer a status.
        self.init(version: try c.decode(String.self, forKey: .version), commit: c.text(.commit) ?? "", os: c.text(.os) ?? "",
                  started: c.time(.started), protocolNumber: (try? c.decode(Int.self, forKey: .protocolNumber)) ?? 1,
                  update: (try? c.decode(Update.self, forKey: .update)) ?? Update(),
                  devices: (try? c.decode([Device].self, forKey: .devices)) ?? [],
                  pending: try? c.decode(Int.self, forKey: .pending), push: try? c.decode(Push.self, forKey: .push))
    }
}

private extension KeyedDecodingContainer {
    /// Nil when the text is missing, empty, or of another type.
    func text(_ k: Key) -> String? {
        guard let s = try? decode(String.self, forKey: k), !s.isEmpty else { return nil }
        return s
    }

    /// Nil when the time is missing, 0, or of another type.
    func time(_ k: Key) -> Int? {
        guard let n = try? decode(Int.self, forKey: k), n > 0 else { return nil }
        return n
    }
}
