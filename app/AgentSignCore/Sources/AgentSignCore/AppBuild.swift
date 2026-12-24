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
    /// `ask`: Apple may be asked for the channel. That can show a sign-in window, so only the app
    /// in front asks, and only once for each build.
    public static func current(ask: Bool) async -> AppBuild? {
        #if targetEnvironment(simulator)
        let profile: Data? = Data()
        #else
        let profile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision").map { (try? Data(contentsOf: $0)) ?? Data() }
        #endif
        return await make(info: Bundle.main.infoDictionary ?? [:], profile: profile,
                          fromStore: ask ? { try await AppTransaction.shared.payloadValue.environment == .production } : nil)
    }
    #endif

    /// `profile`: the embedded provisioning profile, which only a build from Xcode has.
    static func make(info: [String: Any], profile: Data?, fromStore: (() async throws -> Bool)?) async -> AppBuild? {
        // The relay refuses any other form, and the push address with it.
        guard let build = info["CFBundleVersion"] as? String,
              build.range(of: #"^[1-9][0-9]{0,8}\.[0-9]{1,4}\z"#, options: .regularExpression) != nil else { return nil }
        if let profile { return AppBuild(channel: "xcode", build: build, ends: profileEnd(profile)) }
        var channel = Store.channel(build: build)
        if channel == nil, let fromStore {
            // No answer: not a claim about the store.
            channel = (try? await fromStore()) == true ? "appstore" : "testflight"
            Store.setChannel(channel!, build: build)
        }
        guard let channel else { return nil }
        // Apple counts 90 days from the upload, so this is a little early.
        let built = (info["AgentSignBuilt"] as? String).flatMap(Int.init) ?? 0
        return AppBuild(channel: channel, build: build, ends: channel == "testflight" && built > 0 ? built + 90 * 86400 : nil)
    }

    /// The end of a provisioning profile, a signed message around a property list.
    private static func profileEnd(_ data: Data) -> Int? {
        guard let a = data.range(of: Data("<?xml".utf8)), let b = data.range(of: Data("</plist>".utf8), in: a.lowerBound..<data.endIndex),
              let d = try? PropertyListSerialization.propertyList(from: data[a.lowerBound..<b.upperBound], format: nil) as? [String: Any] else { return nil }
        return (d["ExpirationDate"] as? Date).map { Int($0.timeIntervalSince1970) }
    }
}
