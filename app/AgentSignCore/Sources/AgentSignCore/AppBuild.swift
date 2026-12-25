import Foundation
#if os(iOS)
import StoreKit
#endif

/// The channel, the build, and the end date of this app, for the relays (design: "API"). It is a
/// claim for display and planning only.
public struct AppBuild: Codable, Equatable, Sendable {
    /// "xcode", "testflight", or "appstore".
    public var channel: String
    /// "<commits>.<rebuild>"
    public var build: String
    /// When iOS stops opening the app, Unix time. Nil: never, or not known.
    public var ends: Int?

    #if os(iOS)
    /// The running app. Nil when its build has no number, or when the channel is not known yet.
    public static var current: AppBuild? { make(info: info, profile: profile) }

    /// Asks Apple for the channel, once for each build. True when the channel is new. This can wait
    /// for the network or show a sign-in window, so only the app in front asks, and nothing waits
    /// for the answer.
    public static func askChannel() async -> Bool {
        await askChannel(info: info, profile: profile) { try await AppTransaction.shared.payloadValue.environment == .production }
    }

    /// When the profile of a build from Xcode was made. Nil for every other build.
    public static var profileStart: Date? { profile.flatMap { plist($0)?["CreationDate"] as? Date } }

    private static var info: [String: Any] { Bundle.main.infoDictionary ?? [:] }
    private static var profile: Data? {
        #if targetEnvironment(simulator)
        return Data()
        #else
        return Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision").map { (try? Data(contentsOf: $0)) ?? Data() }
        #endif
    }
    #endif

    /// `profile`: the embedded provisioning profile, which only a build from Xcode has.
    static func make(info: [String: Any], profile: Data?) -> AppBuild? {
        guard let build = number(info) else { return nil }
        if let profile { return AppBuild(channel: "xcode", build: build, ends: profileEnd(profile)) }
        guard let channel = Store.channel(build: build) else { return nil }
        // Apple counts 90 days from the upload, so this is a little early.
        let built = (info["AgentSignBuilt"] as? String).flatMap(Int.init) ?? 0
        return AppBuild(channel: channel, build: build, ends: channel == "testflight" && built > 0 ? built + 90 * 86400 : nil)
    }

    static func askChannel(info: [String: Any], profile: Data?, fromStore: () async throws -> Bool) async -> Bool {
        guard let build = number(info), profile == nil, Store.channel(build: build) == nil else { return false }
        // No answer: not a claim about the store.
        Store.setChannel((try? await fromStore()) == true ? "appstore" : "testflight", build: build)
        return true
    }

    /// The build number. The relay refuses any other form, and the push address with it.
    private static func number(_ info: [String: Any]) -> String? {
        guard let build = info["CFBundleVersion"] as? String,
              build.range(of: #"^[1-9][0-9]{0,8}\.[0-9]{1,4}\z"#, options: .regularExpression) != nil else { return nil }
        return build
    }

    private static func profileEnd(_ data: Data) -> Int? {
        (plist(data)?["ExpirationDate"] as? Date).map { Int($0.timeIntervalSince1970) }
    }

    /// The property list in a provisioning profile, which is a signed message around it.
    private static func plist(_ profile: Data) -> [String: Any]? {
        guard let a = profile.range(of: Data("<?xml".utf8)), let b = profile.range(of: Data("</plist>".utf8), in: a.lowerBound..<profile.endIndex) else { return nil }
        return try? PropertyListSerialization.propertyList(from: profile[a.lowerBound..<b.upperBound], format: nil) as? [String: Any]
    }
}
