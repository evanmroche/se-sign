import Foundation

/// Shared state in the App Group, so the app and both extensions see the same relays and pins.
/// The extensions only read it. The app writes it.
public enum Store {
    /// The App Group (AGENT_SIGN_APP_GROUP). The build writes it into each target's Info.plist.
    public static var appGroup: String {
        (Bundle.main.object(forInfoDictionaryKey: "AgentSignAppGroup") as? String) ?? ""
    }
    /// For tests: other defaults.
    static var testDefaults: UserDefaults?
    private static var defaults: UserDefaults? { testDefaults ?? UserDefaults(suiteName: appGroup) }

    private static func get<T: Decodable>(_ key: String, _ type: T.Type) -> T? {
        guard let d = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    private static func set<T: Encodable>(_ key: String, _ value: T) {
        defaults?.set(try? JSONEncoder().encode(value), forKey: key)
    }

    // MARK: Relays

    public static var relays: [Relay] {
        get { get("relays", [Relay].self) ?? [] }
        set { set("relays", newValue) }
    }

    /// The relays, or nil when they cannot be read, as before the first unlock after a start. Nil
    /// also when no relay was ever paired.
    static func readRelays() -> [Relay]? { get("relays", [Relay].self) }

    public static func relay(rk: String) -> Relay? { relays.first { $0.rk == rk } }

    public static func save(_ r: Relay) {
        var all = relays.filter { $0.rk != r.rk && $0.url != r.url }
        all.append(r)
        relays = all.sorted { $0.name < $1.name }
    }

    public static func forget(_ r: Relay) { relays = relays.filter { $0.rk != r.rk } }

    /// Marks whether a relay still lacks this device's current key set. It reads the stored relay
    /// again, so a relay forgotten in the meantime does not come back.
    public static func setKeysStale(_ stale: Bool, rk: String) {
        guard var r = relay(rk: rk), (r.keysStale == true) != stale else { return }
        r.keysStale = stale ? true : nil
        save(r)
    }

    // MARK: Host pins

    /// Host key fingerprint to the owner's name for the host.
    public static var hostPins: [String: String] {
        get { get("hostPins", [String: String].self) ?? [:] }
        set { set("hostPins", newValue) }
    }

    // MARK: Push token

    /// The token that iOS gave this build. Nil when it is from a build for the other push
    /// environment, or from before the environment was kept: iOS gives it again at each start.
    public static var apnsToken: String? {
        get { defaults?.string(forKey: "apnsTokenEnv") == apnsEnv ? defaults?.string(forKey: "apnsToken") : nil }
        set {
            defaults?.set(newValue, forKey: "apnsToken")
            defaults?.set(apnsEnv, forKey: "apnsTokenEnv")
        }
    }

    /// What each relay last received, so the app sends it again only when something changes.
    static func pushSent(_ rk: String) -> PushSent? { get("pushSent.\(rk)", PushSent.self) }
    static func setPushSent(_ s: PushSent?, _ rk: String) {
        if let s { set("pushSent.\(rk)", s) } else { defaults?.removeObject(forKey: "pushSent.\(rk)") }
    }

    /// "development" for Xcode builds, "production" for TestFlight. The build sets AgentSignAPNSEnv.
    public static var apnsEnv: String {
        (Bundle.main.object(forInfoDictionaryKey: "AgentSignAPNSEnv") as? String) ?? "development"
    }

    /// The channel that Apple named for a build. Only the last build is kept.
    static func channel(build: String) -> String? { get("appChannel", [String: String].self)?[build] }
    static func setChannel(_ c: String, build: String) { set("appChannel", [build: c]) }

    // MARK: Activity log

    /// A short local log of answers, newest first, for the app's History list.
    public static var history: [String] {
        get { defaults?.stringArray(forKey: "history") ?? [] }
        set { defaults?.set(Array(newValue.prefix(100)), forKey: "history") }
    }

    public static func log(_ line: String) {
        let f = DateFormatter()
        f.dateFormat = "d MMM HH:mm:ss"
        history = ["\(f.string(from: Date())) \(line)"] + history
    }

    public static func checkContext(now: Date = Date()) -> CheckContext {
        var blobs: [String: Data] = [:]
        for k in PhoneKey.signing { if let n = k.name, let b = Keys.publicKeyBlob(k) { blobs[n] = b } }
        return CheckContext(keyBlobs: blobs, hostPins: hostPins, now: now)
    }
}
