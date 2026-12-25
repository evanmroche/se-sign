import Foundation

/// How a new version gets on the iPhone, and what `app/build.sh` says about it. No side effects.
/// phone-delivery.json holds the setting. No file: the desk installs the app with Xcode.
struct PhoneDelivery: Codable, Equatable {
    enum Channel: String, Codable {
        case xcode
        /// Also for an iPhone with the App Store version: the upload is the same.
        case testflight
    }

    enum Upload: String, Codable {
        /// There is no upload key.
        case off
        /// Touch ID for each upload.
        case ask
        /// The owner agreed that this Mac sends each release without a question.
        case auto
    }

    var channel = Channel.xcode
    var upload = Upload.off
    var keyID = ""
    var issuer = ""
    /// When the owner agreed to automatic uploads (Unix time), and to which text. 0: never.
    var consent = 0
    var consentText = PhoneDelivery.consentText
    /// False: the file is there, and the desk cannot read it. No iPhone step starts then.
    var readable = true

    enum CodingKeys: String, CodingKey {
        case channel, upload, keyID = "key_id", issuer, consent, consentText = "consent_text"
    }

    /// The number of the text that the owner reads before automatic uploads. A new text needs a new yes.
    static let consentText = 2

    /// True only with a saved consent to the present text.
    var auto: Bool { upload == .auto && consent > 0 && consentText == Self.consentText }

    // MARK: The file

    static func url(_ dir: URL) -> URL { dir.appendingPathComponent("phone-delivery.json") }

    static let unreadable = "The desk cannot read phone-delivery.json"
    static let correct = "Correct ~/.config/agent-sign/desk/phone-delivery.json. Or delete it: this Mac then installs the iPhone app with Xcode"
    static let damaged = UpdateError("\(unreadable). \(correct)")

    /// Only a missing file means Xcode. An app from Xcode over the one from TestFlight does harm.
    static func load(_ dir: URL) -> PhoneDelivery {
        do { return try JSONDecoder().decode(PhoneDelivery.self, from: Data(contentsOf: url(dir))) } catch CocoaError.fileReadNoSuchFile { return .init() } catch {
            return .init(readable: false)
        }
    }

    /// It does not replace a file that the desk cannot read.
    func save(_ dir: URL) throws {
        guard readable else { throw Self.damaged }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: Self.url(dir), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.url(dir).path)
    }

    /// Why `agent-sign-desk phone upload` cannot work now. The desk takes the request only while it
    /// runs: a prompt must not open at a later start.
    func cannotSend(key: Bool, build: FleetPlan.Build?, runs: Bool) -> String? {
        if !readable { return Self.damaged.description }
        if channel != .testflight { return "the channel is xcode. Run: agent-sign-desk phone channel testflight" }
        if upload == .off || !key { return "there is no upload key. Run: agent-sign-desk phone key <AuthKey_ID.p8>" }
        if build?.ipa == nil { return "no built app waits for an upload. Run: agent-sign-desk update now" }
        return runs ? nil : "Agent Sign Desk does not run. Start it, then run this again"
    }

    // MARK: The build

    static let steps: [FleetPlan.Reason] = [.archiving, .sending, .appleChecks, .inTestFlight]
    /// The values of build.env that only TestFlight needs.
    static let settings = ["AGENT_SIGN_PROFILE_APP", "AGENT_SIGN_PROFILE_SERVICE", "AGENT_SIGN_PROFILE_CONTENT", "AGENT_SIGN_APPLE_ID"]
    /// How long Apple lets a TestFlight build work.
    static let lifetime: TimeInterval = 90 * 86400

    /// macOS puts the name of the app and "is trying to" before it.
    static func sendReason(_ release: String, _ number: String) -> String { "send Agent Sign \(release) (\(number)) to TestFlight" }

    static let noKey = FleetPlan.Outcome.needsYou("There is no upload key", next: "Run: agent-sign-desk phone key <AuthKey_….p8>", .noKey)

    /// The next build number, "<commits>.<rebuild>": above `last`, the newest one that this desk made.
    static func number(commits: Int, after last: String?) -> String {
        let l = (last ?? "").split(separator: ".").compactMap { Int($0) }
        return "\(commits).\(l.count == 2 && l[0] == commits ? l[1] + 1 : 0)"
    }

    /// build.json of `build.sh archive`.
    struct Made: Decodable {
        var version, build, commit, release, bundle, sha256: String
    }

    /// Why this is not the app that the desk wanted. `info`: the Info.plist in the .ipa. `hash`: of
    /// the .ipa on the disk. nil: all agree.
    static func wrong(_ made: Made, info: [String: Any], hash: String, target t: FleetPlan.Target, number: String, bundle: String) -> String? {
        let checks = [("version", made.version, "CFBundleShortVersionString", t.release), ("release", made.release, "AgentSignRelease", t.release),
                      ("build number", made.build, "CFBundleVersion", number), ("commit", made.commit, "AgentSignCommit", t.commit),
                      ("bundle ID", made.bundle, "CFBundleIdentifier", bundle)]
        for (name, json, key, want) in checks where json != want || info[key] as? String != want { return "The built app has another \(name)" }
        return made.sha256.lowercased() == hash ? nil : "The built app changed after its build"
    }

    // MARK: The exit codes of app/build.sh

    private static let logNext = "Look at ~/Library/Logs/agent-sign-desk.log"

    /// The end of `build.sh archive` that did not work.
    static func archive(_ code: Int32, _ why: String) -> FleetPlan.Outcome {
        switch code {
        case 10, 17: return .needsYou(why, next: "Install Xcode 26 or newer, and open it one time", .noXcode)
        case 11: return .needsYou(why, next: "Run: brew install xcodegen", .noXcodeGen)
        case 12: return .needsYou(why, next: "Correct ~/.config/agent-sign/build.env", .noSettings)
        case 15, 16: return .needsYou(why, next: "Renew the certificate or the profile in your Apple developer account, and install it on this Mac", .signing)
        default: return .failed("The build for TestFlight failed: \(why)", next: logNext)
        }
    }

    /// The end of `build.sh upload` that did not work.
    static func upload(_ code: Int32, _ why: String) -> FleetPlan.Outcome {
        switch code {
        case 40: return .stopped(.needsYou, "The upload has no consent or no key: \(why)", next: "Add the upload key again. Then choose Try again", .noKey)
        case 41: return .stopped(.needsYou, "Apple refused the upload key", next: "Make a new key in App Store Connect, and add it here. Then choose Try again", .badKey)
        case 42: return .taken
        case 43:
            return .stopped(.needsYou, "Apple refused the version: \(why)",
                            next: "Look at App Store Connect. If this version is in the App Store already, make a new patch release", .refused)
        // -1: it ran out of time, so nobody knows its end. The same file tells: 42 then means sent.
        case 44, -1: return .waiting("Cannot reach Apple", .noAnswer)
        case 45: return .stopped(.needsYou, "An agreement waits for you", next: "Accept it in App Store Connect. Then choose Try again", .agreement)
        default: return .failed("The upload failed: \(why)", next: logNext)
        }
    }

    /// The delivery ID in the JSON line that `build.sh upload` prints last. nil: none, or no UUID.
    static func deliveryID(_ output: String) -> String? {
        struct Line: Decodable { var delivery_id: String }
        let line = output.split(whereSeparator: \.isNewline).last ?? ""
        return (try? JSONDecoder().decode(Line.self, from: Data(line.utf8))).flatMap { UUID(uuidString: $0.delivery_id) == nil ? nil : $0.delivery_id }
    }
}

extension PhoneDelivery {
    /// The channel must be there. Another value that is missing gives the setting that sends nothing.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        self.init(channel: try c.decode(Channel.self, forKey: .channel), upload: try c.decodeIfPresent(Upload.self, forKey: .upload) ?? .off,
                  keyID: try c.decodeIfPresent(String.self, forKey: .keyID) ?? "", issuer: try c.decodeIfPresent(String.self, forKey: .issuer) ?? "",
                  consent: try c.decodeIfPresent(Int.self, forKey: .consent) ?? 0, consentText: try c.decodeIfPresent(Int.self, forKey: .consentText) ?? 0)
    }
}
