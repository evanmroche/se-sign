import Foundation

/// Shared state in the App Group, so the app and both extensions see the same relays and pins.
/// The extensions only read it. The app writes it.
public enum Store {
    /// The App Group (AGENT_SIGN_APP_GROUP). The build writes it into each target's Info.plist.
    public static var appGroup: String {
        (Bundle.main.object(forInfoDictionaryKey: "AgentSignAppGroup") as? String) ?? ""
    }
    private static var defaults: UserDefaults? { UserDefaults(suiteName: appGroup) }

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

    /// Stores which request signature version a relay took (`RelayClient.recordAuth`). The
    /// extensions only read the store. The app writes it on the main thread, like all its other
    /// changes, so two changes do not overwrite each other.
    static func noteAuth(rk: String, version: RelayClient.AuthVersion) {
        #if canImport(UIKit)
        guard !Bundle.main.bundlePath.hasSuffix(".appex") else { return }
        DispatchQueue.main.async {
            guard var r = relay(rk: rk), r.noteAuth(version) else { return }
            save(r)
        }
        #endif
    }

    // MARK: Host pins

    /// Host key fingerprint to the owner's name for the host.
    public static var hostPins: [String: String] {
        get { get("hostPins", [String: String].self) ?? [:] }
        set { set("hostPins", newValue) }
    }

    // MARK: Push token

    public static var apnsToken: String? {
        get { defaults?.string(forKey: "apnsToken") }
        set { defaults?.set(newValue, forKey: "apnsToken") }
    }

    /// The token each relay last received, by rk, so the app sends a new one only when it changes.
    public static var tokenSent: [String: String] {
        get { get("tokenSent", [String: String].self) ?? [:] }
        set { set("tokenSent", newValue) }
    }

    /// "development" for Xcode builds, "production" for TestFlight. The build sets AgentSignAPNSEnv.
    public static var apnsEnv: String {
        (Bundle.main.object(forInfoDictionaryKey: "AgentSignAPNSEnv") as? String) ?? "development"
    }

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

#if os(macOS)
extension DeskStore {
    /// The desk's `RelayClient.recordAuth`. A relay that is no longer stored does not come back.
    public func noteAuth(rk: String, version: RelayClient.AuthVersion) {
        // A client can hold an old copy of the relay. Then nothing changes here.
        guard var r = relays.first(where: { $0.rk == rk }), r.noteAuth(version) else { return }
        _ = try? updateRelays { all in
            all.map { r in
                var r = r
                if r.rk == rk { _ = r.noteAuth(version) }
                return r
            }
        }
    }
}
#endif
