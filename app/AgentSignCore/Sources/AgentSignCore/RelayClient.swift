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
    /// True when the call was sent a second time on the same URL, because the connection broke.
    /// The relay may have taken the first one.
    public var resent = false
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
///
/// The HTTP status is not part of what the relay signs. So a call succeeds only with a 2xx status
/// and a body that has the shape of a success and no "error".
///
/// A canceled task throws CancellationError. That says nothing about the relay or its URLs.
public struct RelayClient {
    public let relay: Relay
    let signer: TransportSigner
    let transport: RelayTransport
    let useLocal: Bool

    /// Which address answered.
    public enum Route: String, Sendable { case main, local }

    /// How long the main URL may take before the local URL is tried.
    static let mainTimeoutWithFallback: TimeInterval = 8
    /// How long a URL may take to start its answer when there is no other URL to try.
    static let answerTimeout: TimeInterval = 15
    /// How long a call may take on one URL, with the whole body and every retry on that URL.
    /// A test makes it shorter.
    static var totalTimeout: TimeInterval = 25
    /// The largest answer a call reads. One request holds at most 1 MiB of payload, as base64.
    /// The list holds every pending request.
    static let maxAnswer = 4 << 20
    static let maxList = 32 << 20
    /// After the main URL fails, it is skipped for this long, doubled each time, up to the max.
    static let skipFirst: TimeInterval = 30
    static let skipMax: TimeInterval = 300

    public init(relay: Relay, signer: TransportSigner = EnclaveTransportSigner(), session: URLSession? = nil,
                useLocal: Bool = false) {
        self.relay = relay
        self.signer = signer
        self.useLocal = useLocal
        // Tests pass a session for its configuration (a stub network).
        transport = session.map { RelayTransport(configuration: $0.configuration) } ?? .shared
    }

    /// Stores what a call showed about the relay's request signature version (`Relay.noteAuth`).
    /// It gets the relay's rk and the version, and must read the stored relay again. The app
    /// writes to `Store`. The desk sets `DeskStore.noteAuth` at its start.
    public static var recordAuth: (_ rk: String, _ version: AuthVersion) -> Void = Store.noteAuth

    // MARK: Signatures

    /// Checks the relay's Ed25519 signature over "agent-sign-relay-v1\n" + path + "\n" + body.
    public static func verify(relayKey: String, path: String, body: Data, signature: String) -> Bool {
        guard let k = Data(base64URL: relayKey), let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: k),
              let sig = Data(base64Encoded: signature) else { return false }
        return pub.isValidSignature(sig, for: Data("agent-sign-relay-v1\n\(path)\n".utf8) + body)
    }

    /// The version of the text that the transport key signs for a call. v2 names the relay, so
    /// one relay cannot pass a call on to another relay of the same device.
    public enum AuthVersion: Int, Sendable { case v1 = 1, v2 = 2 }

    /// The bytes the transport key signs for one call. `rk` makes it v2.
    public static func phoneAuthMessage(rk: String? = nil, method: String, path: String, time: Int, nonce: String, body: Data) -> Data {
        let h = Data(SHA256.hash(data: body)).hex
        let head = rk.map { "agent-sign-phone-v2\n\($0)" } ?? "agent-sign-phone-v1"
        return Data("\(head)\n\(method)\n\(path)\n\(time)\n\(nonce)\n\(h)".utf8)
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

    /// Removes this device from the relay. A relay from before this call answers 404.
    public func removeDevice() async throws {
        _ = try await confirmed("DELETE", "/v1/device")
    }

    /// Replaces this device's key set on the relay (design: "Adding and deleting keys").
    /// `keys` maps every key name the device holds to its authorized_keys line. The relay fails
    /// pending requests for a key that is gone, and refuses a name or key another device holds.
    public func updateKeys(_ keys: [String: String]) async throws {
        let took = try await confirmed("POST", "/v1/keys", body: try JSONEncoder().encode(["keys": keys]))
        guard took.keys?.sorted() == keys.keys.sorted() else {
            throw RelayError("\(relay.name) answered with another key set")
        }
    }

    public func sendToken(_ token: String, env: String) async throws {
        _ = try await confirmed("POST", "/v1/token", body: try JSONEncoder().encode(["apns_token": token, "apns_env": env]))
    }

    /// Tells the relay whether the owner is at this device, and which keys can sign now
    /// (design: "Picking the signer by presence").
    public func presence(active: Bool, keys: [String]) async throws {
        struct P: Codable { var active: Bool; var keys: [String] }
        _ = try await confirmed("POST", "/v1/presence", body: try JSONEncoder().encode(P(active: active, keys: keys)))
    }

    struct Confirmation: Codable { var ok: Bool; var keys: [String]? }

    /// A call that changes something on the relay. It succeeds only when the body says ok.
    private func confirmed(_ method: String, _ path: String, body: Data = Data()) async throws -> Confirmation {
        let r = try await call(method, path, body: body)
        guard let c = try? JSONDecoder().decode(Confirmation.self, from: r.body), c.ok else {
            throw RelayError("\(relay.name) did not confirm the call")
        }
        return c
    }

    public func pending() async throws -> [SignRequest] {
        struct List: Codable { var requests: [SignRequest] }
        return try JSONDecoder().decode(List.self, from: try await call("GET", "/v1/requests", maxBytes: Self.maxList).body).requests
    }

    public func fetch(_ id: String) async throws -> SignedResponse {
        try await call("GET", "/v1/requests/\(Self.pathSafe(id))")
    }

    public func answer(_ id: String, approve: Bool, signature: Data? = nil) async throws -> SignRequest {
        struct Answer: Codable { var approve: Bool; var signature: String? }
        let body = try JSONEncoder().encode(Answer(approve: approve, signature: signature?.base64EncodedString()))
        do {
            return try await call("POST", "/v1/requests/\(Self.pathSafe(id))/answer", body: body).request()
        } catch let e as RelayError where e.status == 409 && (e.failedOver || e.resent) {
            // The relay may have taken this answer before the connection failed. Then the retry
            // finds the request answered already, the way this answer left it.
            if let c = e.current, c.state == (approve ? "approved" : "denied") { return c }
            throw e
        }
    }

    /// True when the relay answers at its URL with a response that the pinned key signed, an
    /// error included. It sends no secret: a device that is not paired yet gets a signed 401.
    /// It asks for a random request ID. The relay signs the path with its answer, so an answer
    /// recorded earlier does not fit.
    public func provesKey() async -> Bool {
        do {
            _ = try await fetch(Self.randomID())
            return true
        } catch let e as RelayError {
            return !e.unreachable && !e.unsigned && e.status != nil
        } catch {
            return false
        }
    }

    /// Why this device cannot use the relay at its URL, or nil when it can. The list shows that
    /// the relay takes this device's calls. An answer recorded earlier can pass that, so the
    /// relay must also prove its key.
    public func problem() async -> String? {
        do { _ = try await pending() } catch { return "\(error)" }
        return await provesKey() ? nil : "\(relay.name) did not prove its key there"
    }

    /// 16 random bytes as b64url: a nonce, in the form of a request ID.
    private static func randomID() -> String {
        var b = Data(count: 16)
        _ = b.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        return b.base64URL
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

    /// For tests: forgets every route failure, and which relays speak v1.
    static func resetRoutes() {
        RouteMemory.shared.reset()
        AuthMemory.shared.reset()
    }

    private func call(_ method: String, _ path: String, body: Data = Data(), auth: Bool = true,
                      maxBytes: Int = RelayClient.maxAnswer) async throws -> SignedResponse {
        let order = routes()
        var lastError: RelayError?
        for (i, (base, route)) in order.enumerated() {
            try Task.checkCancellation()
            do {
                let r = try await exchange(method, path, base: base, body: body, auth: auth, maxBytes: maxBytes,
                                           firstAnswer: route == .main && order.count > 1 ? Self.mainTimeoutWithFallback : Self.answerTimeout)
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

    /// One call on one URL, in the request signature version that the relay speaks. A 401 that
    /// the relay signed tries the other version once, unless the relay is marked v2.
    private func exchange(_ method: String, _ path: String, base: URL, body: Data, auth: Bool, maxBytes: Int,
                          firstAnswer: TimeInterval) async throws -> SignedResponse {
        let end = ProcessInfo.processInfo.systemUptime + Self.totalTimeout
        func once(_ version: AuthVersion?) async throws -> SignedResponse {
            let left = end - ProcessInfo.processInfo.systemUptime
            return try await send(method, path, base: base, body: body, version: version, maxBytes: maxBytes,
                                  firstAnswer: min(firstAnswer, left), total: left)
        }
        // The one-time pairing code is sent only once.
        guard auth else { return try await once(nil) }
        let versions = AuthMemory.shared.versions(relay)
        for (i, version) in versions.enumerated() {
            do {
                let r: SignedResponse
                do {
                    r = try await once(version)
                } catch let e as Unreachable where e.brokenConnection {
                    // A pooled connection that the other side closed breaks at the first use.
                    do { r = try await once(version) } catch var e as RelayError {
                        e.resent = true
                        throw e
                    }
                }
                noteAuth(version)
                return r
            } catch let e as RelayError where e.status == 401 && !e.unsigned && i + 1 < versions.count {
                continue
            }
        }
        throw RelayError("unauthorized", status: 401) // not reached: the last version returns or throws
    }

    /// The relay took a call of this version.
    private func noteAuth(_ version: AuthVersion) {
        AuthMemory.shared.worked(version, relay)
        var r = relay
        guard r.noteAuth(version) else { return }
        AuthMemory.shared.note(r)
        Self.recordAuth(relay.rk, version)
    }

    /// A network error: no answer came back, so another route may work.
    struct Unreachable: Error {
        let error: Error
        /// The connection ended without a whole answer. A new connection may work at once.
        var brokenConnection: Bool {
            let code = (error as? URLError)?.code
            return code == .networkConnectionLost || code == .badServerResponse
        }
    }

    private func send(_ method: String, _ path: String, base: URL, body: Data, version: AuthVersion?, maxBytes: Int,
                      firstAnswer: TimeInterval, total: TimeInterval) async throws -> SignedResponse {
        guard var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw RelayError("bad relay URL")
        }
        let fullPath = (comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path) + path
        comps.path = fullPath
        guard let url = comps.url else { throw RelayError("bad relay URL") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = firstAnswer
        if !body.isEmpty || method == "POST" {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let version {
            // A fresh time and nonce for each try: the relay refuses a nonce it has seen.
            let time = Int(Date().timeIntervalSince1970)
            let nonce = Self.randomID()
            let sig = try signer.sign(Self.phoneAuthMessage(rk: version == .v2 ? relay.rk : nil, method: method, path: fullPath,
                                                            time: time, nonce: nonce, body: body))
            req.setValue(String(time), forHTTPHeaderField: "Agent-Sign-Time")
            req.setValue(nonce, forHTTPHeaderField: "Agent-Sign-Nonce")
            req.setValue(sig.base64EncodedString(), forHTTPHeaderField: "Agent-Sign-Auth")
        }
        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await transport.load(req, firstAnswer: firstAnswer, total: total, maxBytes: maxBytes)
        } catch let e as CancellationError {
            throw e
        } catch is RelayTransport.TooLarge {
            var e = RelayError("\(relay.name) answered with more than \(maxBytes >> 20) MiB")
            e.unsigned = true
            throw e
        } catch {
            throw Unreachable(error: error)
        }
        guard let http = resp as? HTTPURLResponse else { throw RelayError("no HTTP response") }
        let signed = SignedResponse(path: fullPath, body: data,
                                    signature: http.value(forHTTPHeaderField: "Agent-Sign-Signature") ?? "")
        // A response that the pinned relay key did not sign is dropped, errors included.
        guard signed.verify(with: relay) else {
            var e = RelayError("\(relay.name) answered without a valid relay signature (HTTP \(http.statusCode))",
                               status: http.statusCode)
            e.unsigned = true
            throw e
        }
        // The status is not signed, so a signed error stays an error with any status.
        struct E: Decodable {
            var error: String?
            var present = false
            enum K: String, CodingKey { case error }
            init(from d: Decoder) throws {
                let c = try d.container(keyedBy: K.self)
                present = c.contains(.error)
                error = try? c.decode(String.self, forKey: .error)
            }
        }
        let failure = try? JSONDecoder().decode(E.self, from: data)
        guard (200..<300).contains(http.statusCode), failure?.present == false else {
            throw RelayError(failure?.error ?? "HTTP \(http.statusCode)", status: http.statusCode,
                             current: http.statusCode == 409 ? try? signed.request() : nil)
        }
        return signed
    }
}

/// Per pairing: which request signature version the relay speaks. In memory only. The lasting
/// mark is `Relay.authV2`. Shared by every RelayClient in the process.
final class AuthMemory: @unchecked Sendable {
    static let shared = AuthMemory()
    /// How long a relay that took only v1 gets v1 first.
    static let v1For: TimeInterval = 600

    private let lock = NSLock()
    private var v1Until: [String: Date] = [:]
    /// Pairings seen with the mark. A client can hold a copy of the relay from before the mark.
    private var marked = Set<String>()

    /// A new pairing of the same relay starts again.
    private func id(_ r: Relay) -> String { "\(r.rk) \(r.paired.timeIntervalSince1970)" }

    /// Remembers the mark for clients that hold an older copy of the relay.
    func note(_ r: Relay) {
        lock.lock(); defer { lock.unlock() }
        if r.authV2 == true { marked.insert(id(r)) }
    }

    /// The versions to try, in order. A relay marked v2 never gets v1.
    func versions(_ r: Relay, now: Date = Date()) -> [RelayClient.AuthVersion] {
        note(r)
        lock.lock(); defer { lock.unlock() }
        if marked.contains(id(r)) { return [.v2] }
        return (v1Until[id(r)] ?? .distantPast) > now ? [.v1, .v2] : [.v2, .v1]
    }

    func worked(_ version: RelayClient.AuthVersion, _ r: Relay, now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        if version == .v2 {
            v1Until[id(r)] = nil
        } else if (v1Until[id(r)] ?? .distantPast) <= now {
            // The time does not grow with each v1 call, so v2 gets a new try after it.
            v1Until[id(r)] = now.addingTimeInterval(Self.v1For)
        }
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        v1Until = [:]
        marked = []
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
