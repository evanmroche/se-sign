import CryptoKit
import Foundation

/// The Request object from the relay (design: "The Request object").
public struct SignRequest: Codable, Equatable, Identifiable {
    public struct Caller: Codable, Equatable {
        public var uid: Int?
        public var user: String?
        public var pid: Int?
        public var exe: String?
        public var cmdline: String?
        public var cwd: String?
        public var chain: [String]?
    }

    public struct Bind: Codable, Equatable {
        public var hostKey: String
        public var sessionID: String
        public var signature: String
        public var forwarding: Bool

        enum CodingKeys: String, CodingKey {
            case hostKey = "host_key", sessionID = "session_id", signature, forwarding
        }
    }

    public var id: String
    public var relay: String
    public var rk: String
    public var state: String
    public var created: Int
    public var expires: Int
    public var key: String
    public var publicKey: String
    public var data: String
    public var flags: UInt32?
    public var caller: Caller?
    public var binds: [Bind]?
    public var payload: String?
    public var result: String?
    /// The repo's remote URL that the git wrapper sent with the payload (VM says).
    public var remote: String?
    /// The paired device the request belongs to (design: "Several signer devices").
    public var device: String?
    /// The other devices asked for the same signature at once (a sign-any request). The first
    /// Approve or Deny on any of them ends it on all.
    public var others: [String]?

    enum CodingKeys: String, CodingKey {
        case id, relay, rk, state, created, expires, key, publicKey = "public_key", data, flags, caller,
             binds, payload, result, remote, device, others
    }
}

/// A paired relay, as the app stores it.
public struct Relay: Codable, Equatable, Identifiable, Hashable {
    public var name: String
    public var url: URL
    /// The relay's Ed25519 public key, raw 32 bytes, base64url.
    public var key: String
    public var paired: Date
    /// True when this device's keys changed and the relay has not taken the new set yet
    /// (`RelayClient.updateKeys`). The device tries again later. Nil in files from before.
    public var keysStale: Bool?
    /// The relay's loopback address, such as http://127.0.0.1:7443, for a relay on this Mac.
    /// Only the desk app sets and uses it, as the fallback when `url` cannot be reached
    /// (design: "Offline fallback"). Nil in files from before, and always nil on the iPhone.
    public var localURL: URL?
    /// When the relay first took a call signed with v2, without a v1 call after it. Nil in files
    /// from before.
    public var authV2Since: Date?
    /// True when v2 has worked for more than `authV2Settle`. This device then never sends v1 to
    /// this relay again. A new pairing starts without the mark. Nil in files from before.
    public var authV2: Bool?
    /// This device's name on the relay, from the pairing. Only the desk stores it. Nil in files
    /// from before.
    public var device: String?

    /// A relay update that rolls back does so soon. The mark waits for this time, so a relay that
    /// went back to v1 does not lock the device out.
    static let authV2Settle: TimeInterval = 3600

    /// Records that the relay took a call of this version. True when that changed the record.
    mutating func noteAuth(_ version: RelayClient.AuthVersion, now: Date = Date()) -> Bool {
        guard authV2 != true else { return false }
        guard version == .v2 else {
            defer { authV2Since = nil }
            return authV2Since != nil
        }
        // A start in the future comes from a clock that was wrong.
        guard let since = authV2Since, since <= now else {
            authV2Since = now
            return true
        }
        guard now.timeIntervalSince(since) > Self.authV2Settle else { return false }
        authV2 = true
        return true
    }

    public var id: String { rk }

    /// Accepts only plain HTTP to a literal loopback address with a port and no path. The relay
    /// signs every response, so this path is as authenticated as `url`; the rules keep it on
    /// this Mac and keep the signed path the same.
    public static func checkLocalURL(_ s: String) throws -> URL {
        let s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = URLComponents(string: s),
              c.scheme == "http", c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              c.path.isEmpty || c.path == "/",
              let host = c.percentEncodedHost, host == "127.0.0.1" || host == "[::1]" || host == "::1",
              let port = c.port, (1...65535).contains(port),
              let pr = c.rangeOfPort, s[pr] == String(port),
              let u = c.url else {
            throw WireError("local URL must be http://127.0.0.1:<port> or http://[::1]:<port>")
        }
        return u
    }

    /// The first 8 bytes of SHA-256 of the relay key, as hex (design: "Relay identity").
    public var rk: String { Relay.rk(for: Data(base64URL: key) ?? Data()) }

    public static func rk(for key: Data) -> String { Data(SHA256.hash(data: key).prefix(8)).hex }

    public init(name: String, url: URL, key: String, paired: Date = Date()) {
        self.name = name
        self.url = url
        self.key = key
        self.paired = paired
    }
}

/// A `agentsign://pair?...` link (design: "Relay identity and pairing"). An app that is built with
/// its own URL scheme (AGENT_SIGN_URL_SCHEME) also takes links with that scheme.
public struct PairingLink: Equatable {
    public var name: String
    public var url: URL
    public var key: Data
    public var code: String
    /// The relay's loopback address (`local=`), for the desk app only. `relay` leaves it out,
    /// so the iPhone never stores it.
    public var local: URL?

    /// The URL schemes in this app's Info.plist.
    static func appSchemes(_ info: [String: Any]? = Bundle.main.infoDictionary) -> [String] {
        (info?["CFBundleURLTypes"] as? [[String: Any]] ?? []).flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
    }

    public init(_ s: String) throws { try self.init(s, schemes: Self.appSchemes()) }

    init(_ s: String, schemes: [String]) throws {
        let s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = URLComponents(string: s), let scheme = c.scheme,
              scheme == "agentsign" || schemes.contains(scheme), c.host == "pair" else { throw WireError("not an Agent Sign pairing link") }
        var q: [String: String] = [:]
        for item in c.queryItems ?? [] { q[item.name] = item.value }
        guard q["v"] == "1" else { throw WireError("unsupported pairing link version") }
        // The name becomes the certificate principal, so it is kept simple (security review M3).
        guard let name = q["name"], KeyNames.isValidRelayName(name) else {
            throw WireError("pairing link name must be 1 to 32 of a-z, 0-9, and -")
        }
        // The relay URL must be HTTPS: the phone talks to it through a TLS front (a reverse proxy or Tailscale Serve).
        guard let u = q["url"].flatMap(URL.init(string:)), u.scheme == "https", u.host != nil else {
            throw WireError("pairing link URL must be https")
        }
        // The owner reads this URL before pairing. A user part can look like the host.
        guard let uc = URLComponents(url: u, resolvingAgainstBaseURL: false),
              uc.user == nil, uc.password == nil, uc.query == nil, uc.fragment == nil else {
            throw WireError("pairing link URL must have no user, password, query, or fragment")
        }
        guard let k = q["key"].flatMap({ Data(base64URL: $0) }), k.count == 32 else {
            throw WireError("pairing link key must be 32 bytes")
        }
        guard let code = q["code"], let cb = Data(base64URL: code), cb.count == 16 else {
            throw WireError("pairing link code must be 16 bytes")
        }
        self.name = name
        self.url = u
        self.key = k
        self.code = code
        // An invalid local address is dropped, not refused: the iPhone reads the same link
        // and never uses it, so it must not stop the pairing.
        local = q["local"].flatMap { try? Relay.checkLocalURL($0) }
    }

    public var relay: Relay { Relay(name: name, url: url, key: key.base64URL) }
}
