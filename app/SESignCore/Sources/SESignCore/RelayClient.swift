import CryptoKit
import Foundation

public struct RelayError: Error, CustomStringConvertible {
    public let description: String
    public var status: Int?
    /// For a 409: the request in its current state.
    public var current: SignRequest?
    /// True when the call failed over to the local URL after the main URL failed. The main
    /// URL may have taken the call before it failed.
    public var failedOver = false
    /// True when no route answered at all: a network error, not an answer from the relay.
    public var unreachable = false
    /// True when an answer came back without a valid signature of the pinned relay key.
    public var unsigned = false
    public init(_ d: String, status: Int? = nil, current: SignRequest? = nil) {
        description = d
        self.status = status
        self.current = current
    }
}

/// A relay response whose Ed25519 signature verified. The service extension passes it to the
/// content extension in the notification, which verifies it again before it uses it.
public struct SignedResponse: Codable, Equatable {
    public var path: String
    public var body: Data
    public var signature: String

    public func verify(with relay: Relay) -> Bool {
        RelayClient.verify(relayKey: relay.key, path: path, body: body, signature: signature)
    }

    public func request() throws -> SignRequest { try JSONDecoder().decode(SignRequest.self, from: body) }
}

/// Talks to one relay (design: "API"). Every response must carry a valid relay signature,
/// and every call except pairing carries the phone's transport signature.
///
/// With `useLocal` and a `Relay.localURL`, a call that cannot reach `relay.url` is sent again
/// to the local URL (design: "Offline fallback"). Only a network error fails over: any signed
/// answer, an error included, is the relay's real answer. Only the desk app sets `useLocal`.
public struct RelayClient {
    public let relay: Relay
    let signer: TransportSigner
    let session: URLSession
    let useLocal: Bool

    /// Which address answered.
    public enum Route: String, Sendable { case main, local }

    /// How long the main URL may take before the local URL is tried.
    static let mainTimeoutWithFallback: TimeInterval = 8
    /// After the main URL fails, it is skipped for this long, doubled each time, up to the max.
    static let skipFirst: TimeInterval = 30
    static let skipMax: TimeInterval = 300

    public init(relay: Relay, signer: TransportSigner = EnclaveTransportSigner(), session: URLSession? = nil,
                useLocal: Bool = false) {
        self.relay = relay
        self.signer = signer
        self.useLocal = useLocal
        if let session {
            self.session = session
        } else {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 15
            c.httpCookieStorage = nil
            c.urlCache = nil
            self.session = URLSession(configuration: c)
        }
    }

    // MARK: Signatures

    /// Checks the relay's Ed25519 signature over "se-sign-relay-v1\n" + path + "\n" + body.
    public static func verify(relayKey: String, path: String, body: Data, signature: String) -> Bool {
        guard let k = Data(base64URL: relayKey), let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: k),
              let sig = Data(base64Encoded: signature) else { return false }
        return pub.isValidSignature(sig, for: Data("se-sign-relay-v1\n\(path)\n".utf8) + body)
    }

    /// The bytes the transport key signs for one call.
    public static func phoneAuthMessage(method: String, path: String, time: Int, nonce: String, body: Data) -> Data {
        let h = Data(SHA256.hash(data: body)).hex
        return Data("se-sign-phone-v1\n\(method)\n\(path)\n\(time)\n\(nonce)\n\(h)".utf8)
    }

    // MARK: Calls

    public struct PairResult: Codable { public var relay: String; public var rk: String }

    struct PairBody: Codable {
        var code, device: String
        var apnsToken, apnsEnv, transportKey: String
        var keys: [String: String]
        enum CodingKeys: String, CodingKey {
            case code, device, apnsToken = "apns_token", apnsEnv = "apns_env", transportKey = "transport_key", keys
        }
    }

    /// `keys` maps each key name to its authorized_keys line (design: pairing).
    public func pair(code: String, device: String, apnsToken: String, apnsEnv: String, keys: [String: String],
                     transportKey: Data) async throws -> PairResult {
        let body = PairBody(code: code, device: device, apnsToken: apnsToken, apnsEnv: apnsEnv,
                            transportKey: transportKey.base64EncodedString(), keys: keys)
        let r = try await call("POST", "/v1/pair", body: try JSONEncoder().encode(body), auth: false)
        return try JSONDecoder().decode(PairResult.self, from: r.body)
    }

    /// Replaces this device's key set on the relay (design: "Adding and deleting keys").
    /// `keys` maps every key name the device holds to its authorized_keys line. The relay fails
    /// pending requests for a key that is gone, and refuses a name or key another device holds.
    public func updateKeys(_ keys: [String: String]) async throws {
        _ = try await call("POST", "/v1/keys", body: try JSONEncoder().encode(["keys": keys]))
    }

    public func sendToken(_ token: String, env: String) async throws {
        _ = try await call("POST", "/v1/token", body: try JSONEncoder().encode(["apns_token": token, "apns_env": env]))
    }

    /// Tells the relay whether the owner is at this device, and which keys can sign now
    /// (design: "Picking the signer by presence").
    public func presence(active: Bool, keys: [String]) async throws {
        struct P: Codable { var active: Bool; var keys: [String] }
        _ = try await call("POST", "/v1/presence", body: try JSONEncoder().encode(P(active: active, keys: keys)))
    }

    public func pending() async throws -> [SignRequest] {
        struct List: Codable { var requests: [SignRequest] }
        return try JSONDecoder().decode(List.self, from: try await call("GET", "/v1/requests").body).requests
    }

    public func fetch(_ id: String) async throws -> SignedResponse {
        try await call("GET", "/v1/requests/\(Self.pathSafe(id))")
    }

    public func answer(_ id: String, approve: Bool, signature: Data? = nil) async throws -> SignRequest {
        struct Answer: Codable { var approve: Bool; var signature: String? }
        let body = try JSONEncoder().encode(Answer(approve: approve, signature: signature?.base64EncodedString()))
        do {
            return try await call("POST", "/v1/requests/\(Self.pathSafe(id))/answer", body: body).request()
        } catch let e as RelayError where e.status == 409 && e.failedOver {
            // The main URL may have taken this answer before it failed. Then the retry on the
            // local URL finds the request answered already, the way this answer left it.
            if let c = e.current, c.state == (approve ? "approved" : "denied") { return c }
            throw e
        }
    }

    /// True when the relay answers at its URL with a response that the pinned key signed, an
    /// error included. It sends no secret: a device that is not paired yet gets a signed 401.
    public func provesKey() async -> Bool {
        do {
            _ = try await pending()
            return true
        } catch let e as RelayError {
            return !e.unreachable && !e.unsigned && e.status != nil
        } catch {
            return false
        }
    }

    /// Request IDs are b64url. Anything else could change the path, so it is refused.
    static func pathSafe(_ id: String) -> String {
        id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } ? id : "invalid"
    }

    /// The addresses to try, in order. The main URL comes first unless it failed recently.
    func routes(now: Date = Date()) -> [(URL, Route)] {
        guard useLocal, let local = relay.localURL else { return [(relay.url, .main)] }
        return RouteMemory.shared.skipMain(relay.rk, now: now)
            ? [(local, .local), (relay.url, .main)]
            : [(relay.url, .main), (local, .local)]
    }

    /// The route of the last call that got a signed answer from this relay, or nil.
    public static func lastRoute(_ rk: String) -> Route? { RouteMemory.shared.last(rk) }

    /// For tests: forgets every route failure.
    static func resetRoutes() { RouteMemory.shared.reset() }

    private func call(_ method: String, _ path: String, body: Data = Data(), auth: Bool = true) async throws -> SignedResponse {
        let order = routes()
        var lastError: RelayError?
        for (i, (base, route)) in order.enumerated() {
            do {
                let r = try await send(method, path, base: base, body: body, auth: auth,
                                       timeout: route == .main && order.count > 1 ? Self.mainTimeoutWithFallback : nil)
                RouteMemory.shared.answered(relay.rk, route: route)
                return r
            } catch let e as Unreachable {
                if route == .main && order.count > 1 { RouteMemory.shared.mainFailed(relay.rk) }
                lastError = RelayError("Cannot reach \(relay.name)\(order.count > 1 ? " (\(route == .main ? relay.url.host ?? "main" : "local"))" : ""): \(e.error.localizedDescription)")
            } catch var e as RelayError {
                e.failedOver = i > 0
                throw e
            }
        }
        var e = lastError ?? RelayError("Cannot reach \(relay.name)")
        e.unreachable = true
        throw e
    }

    /// A network error: no answer came back, so another route may work.
    struct Unreachable: Error { let error: Error }

    private func send(_ method: String, _ path: String, base: URL, body: Data, auth: Bool,
                      timeout: TimeInterval?) async throws -> SignedResponse {
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw RelayError("bad relay URL")
        }
        let fullPath = (comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path) + path
        comps.path = fullPath
        guard let url = comps.url else { throw RelayError("bad relay URL") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let timeout { req.timeoutInterval = timeout }
        if !body.isEmpty || method == "POST" {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if auth {
            // A fresh time and nonce for each route: the relay refuses a nonce it has seen.
            let time = Int(Date().timeIntervalSince1970)
            var nb = Data(count: 16)
            _ = nb.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
            let nonce = nb.base64URL
            let sig = try signer.sign(Self.phoneAuthMessage(method: method, path: fullPath, time: time, nonce: nonce, body: body))
            req.setValue(String(time), forHTTPHeaderField: "SE-Sign-Time")
            req.setValue(nonce, forHTTPHeaderField: "SE-Sign-Nonce")
            req.setValue(sig.base64EncodedString(), forHTTPHeaderField: "SE-Sign-Auth")
        }
        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw Unreachable(error: error)
        }
        guard let http = resp as? HTTPURLResponse else { throw RelayError("no HTTP response") }
        let signed = SignedResponse(path: fullPath, body: data,
                                    signature: http.value(forHTTPHeaderField: "SE-Sign-Signature") ?? "")
        // A response that the pinned relay key did not sign is dropped, errors included.
        guard signed.verify(with: relay) else {
            var e = RelayError("\(relay.name) answered without a valid relay signature (HTTP \(http.statusCode))",
                               status: http.statusCode)
            e.unsigned = true
            throw e
        }
        guard (200..<300).contains(http.statusCode) else {
            struct E: Codable { var error: String? }
            let msg = (try? JSONDecoder().decode(E.self, from: data).error) ?? nil
            throw RelayError(msg ?? "HTTP \(http.statusCode)", status: http.statusCode,
                             current: http.statusCode == 409 ? try? signed.request() : nil)
        }
        return signed
    }
}

/// Per relay: when the main URL failed, and which route answered last. Shared by every
/// RelayClient in the process, because the desk makes a new client for each poll.
final class RouteMemory: @unchecked Sendable {
    static let shared = RouteMemory()
    private let lock = NSLock()
    private var skipUntil: [String: Date] = [:]
    private var skipFor: [String: TimeInterval] = [:]
    private var lastRoute: [String: RelayClient.Route] = [:]

    func skipMain(_ rk: String, now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (skipUntil[rk] ?? .distantPast) > now
    }

    func mainFailed(_ rk: String, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        let wait = min((skipFor[rk].map { $0 * 2 }) ?? RelayClient.skipFirst, RelayClient.skipMax)
        skipFor[rk] = wait
        skipUntil[rk] = now.addingTimeInterval(wait)
    }

    func answered(_ rk: String, route: RelayClient.Route) {
        lock.lock(); defer { lock.unlock() }
        lastRoute[rk] = route
        if route == .main {
            skipFor[rk] = nil
            skipUntil[rk] = nil
        }
    }

    func last(_ rk: String) -> RelayClient.Route? {
        lock.lock(); defer { lock.unlock() }
        return lastRoute[rk]
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        skipUntil = [:]
        skipFor = [:]
        lastRoute = [:]
    }
}
