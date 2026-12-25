import CryptoKit
import Foundation

public struct RelayError: Error, CustomStringConvertible {
    public internal(set) var description: String
    public var status: Int?
    /// For a 409: the request in its current state.
    public var current: SignRequest?
    /// True when the call failed over to the local URL after the main URL failed. The main
    /// URL may have taken the call before it failed.
    public var failedOver = false
    /// True when the call was sent a second time on the same URL, because the connection broke.
    /// The relay may have taken the first one.
    public var resent = false
    /// True when the relay may have refused only the nonce, because URLSession sent the call twice.
    var usedNonce = false
    /// True when no route answered at all: a network error, not an answer from the relay.
    public var unreachable = false
    /// The network error of an unreachable relay, and how many seconds the call took.
    var network: URLError.Code?
    var waited: Int?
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
    public static let answerTimeout: TimeInterval = 15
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

    /// The version of this app, as `ReleaseVersion.text`. Each signed call carries it. The app, its
    /// extensions, and the desk set it at their start.
    public static var appVersion: String {
        get { versionLock.lock(); defer { versionLock.unlock() }; return version }
        set { versionLock.lock(); defer { versionLock.unlock() }; version = newValue }
    }
    // iOS can start one extension process for several pushes: one push sets it while another reads.
    private static let versionLock = NSLock()
    private static var version = "0.0.0+dev"

    /// The protocol that this app speaks (design: "API"). A relay with a higher number needs a
    /// newer app.
    public static let protocolNumber = 1

    // MARK: Signatures

    /// Checks the relay's Ed25519 signature over "agent-sign-relay-v1\n" + path + "\n" + body.
    public static func verify(relayKey: String, path: String, body: Data, signature: String) -> Bool {
        guard let k = Data(base64URL: relayKey), let pub = try? Curve25519.Signing.PublicKey(rawRepresentation: k),
              let sig = Data(base64Encoded: signature) else { return false }
        return pub.isValidSignature(sig, for: Data("agent-sign-relay-v1\n\(path)\n".utf8) + body)
    }

    /// The bytes the transport key signs for one call. `rk` ties the call to one relay.
    public static func phoneAuthMessage(rk: String, method: String, path: String, time: Int, nonce: String, version: String,
                                        body: Data) -> Data {
        let h = Data(SHA256.hash(data: body)).hex
        return Data("agent-sign-phone-v1\n\(rk)\n\(method)\n\(path)\n\(time)\n\(nonce)\n\(version)\n\(h)".utf8)
    }

    // MARK: Calls

    public struct PairResult: Decodable {
        public var relay, rk: String
        /// The SHA-256 of the body that the relay took, as hex.
        var bodySHA256: String
        var protocolNumber: Int?
        /// How the relay sends banners. Nil: an older relay, which does not say.
        public var push: RelayStatus.Push?
        /// What to tell the owner when the relay speaks a newer protocol than this app. The pairing
        /// is good: a relay also accepts the apps of the release before it.
        public var updateNotice: String? {
            (protocolNumber ?? 1) > RelayClient.protocolNumber ? RelayClient.newerText(relay) : nil
        }
        enum CodingKeys: String, CodingKey { case relay, rk, bodySHA256 = "body_sha256", protocolNumber = "protocol", push }
    }

    struct PairBody: Codable {
        var code, device: String
        var apnsToken, apnsEnv, transportKey: String
        var keys: [String: String]
        enum CodingKeys: String, CodingKey {
            case code, device, apnsToken = "apns_token", apnsEnv = "apns_env", transportKey = "transport_key", keys
        }
    }

    /// `keys` maps each key name to its authorized_keys line (design: pairing).
    ///
    /// No key of this device signs this call, so a proxy can put its own keys in it. The signed
    /// answer names the body that the relay took. Any other body than the one sent here is refused.
    /// The caller stores the relay only after this returns.
    public func pair(code: String, device: String, apnsToken: String, apnsEnv: String, keys: [String: String],
                     transportKey: Data) async throws -> PairResult {
        let body = PairBody(code: code, device: device, apnsToken: apnsToken, apnsEnv: apnsEnv,
                            transportKey: transportKey.base64EncodedString(), keys: keys)
        // Encoded once: the order of the keys can change with each run of the encoder.
        let sent = try JSONEncoder().encode(body)
        let r: SignedResponse
        do {
            r = try await call("POST", "/v1/pair", body: sent, auth: false)
        } catch var e as RelayError {
            // A proxy can pair its own keys and then send back an error.
            if e.description.hasSuffix(".") { e.description.removeLast() }
            e.description += ". Before you try again, look for a device that you did not pair. On the relay's machine, run: sudo agent-sign devices"
            throw e
        }
        guard let took = try? JSONDecoder().decode(PairResult.self, from: r.body),
              took.bodySHA256 == Data(SHA256.hash(data: sent)).hex else {
            throw RelayError("\(relay.name) did not confirm the keys that this device sent. Something between them may have changed the keys, so this device did not keep the pairing. On the relay's machine, run: sudo agent-sign unpair. That removes every device. Then pair each device again.")
        }
        return took
    }

    /// The relay speaks a protocol that this app does not know.
    private static func newerText(_ relay: String) -> String {
        "\(relay) is newer than this app. Update Agent Sign on this device"
    }

    /// The relay's version, the state of its updater, and the versions of the paired devices.
    public func status() async throws -> RelayStatus {
        try JSONDecoder().decode(RelayStatus.self, from: try await call("GET", "/v1/status").body)
    }

    /// Asks the relay to check for an update now. The relay fetches and checks the release itself.
    /// A relay with updates turned off answers 409 with the reason.
    public func requestUpdate() async throws -> RelayStatus.Update {
        struct Answer: Decodable { var update: RelayStatus.Update }
        return try JSONDecoder().decode(Answer.self, from: try await call("POST", "/v1/update").body).update
    }

    /// Removes this device from the relay.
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

    struct TokenBody: Encodable {
        var apnsToken, apnsEnv: String
        var notifyKey: Data?
        var app: AppBuild?
        enum CodingKeys: String, CodingKey { case apnsToken = "apns_token", apnsEnv = "apns_env", notifyKey = "notify_key", app }
    }

    /// `token`: empty for no banners. `notifyKey` seals what the relay puts in its pushes.
    public func sendToken(_ token: String, env: String, notifyKey: Data? = nil, app: AppBuild? = nil) async throws {
        let body = TokenBody(apnsToken: token, apnsEnv: env, notifyKey: notifyKey, app: app)
        _ = try await confirmed("POST", "/v1/token", body: try JSONEncoder().encode(body))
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

    /// `within`: how long the relay may take to start its answer.
    public func pending(within: TimeInterval = RelayClient.answerTimeout) async throws -> [SignRequest] {
        struct List: Codable { var requests: [SignRequest] }
        return try JSONDecoder().decode(List.self, from: try await call("GET", "/v1/requests", maxBytes: Self.maxList, within: within).body).requests
    }

    /// `within`: how long the relay may take to start its answer.
    public func fetch(_ id: String, within: TimeInterval = RelayClient.answerTimeout) async throws -> SignedResponse {
        try await call("GET", "/v1/requests/\(Self.pathSafe(id))", within: within)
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

    /// This device's clock minus the relay's, from the `Date` header of the last answer that the
    /// relay signed. The header itself is not signed, so use it only for a time on the screen.
    public static func clockAhead(_ rk: String) -> TimeInterval? { RouteMemory.shared.clockAhead(rk) }

    private static let httpDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return f
    }()

    /// For tests: forgets every route failure.
    static func resetRoutes() { RouteMemory.shared.reset() }

    private func call(_ method: String, _ path: String, body: Data = Data(), auth: Bool = true,
                      maxBytes: Int = RelayClient.maxAnswer,
                      within: TimeInterval = RelayClient.answerTimeout) async throws -> SignedResponse {
        let order = routes(), start = ProcessInfo.processInfo.systemUptime
        var lastError: RelayError?
        for (i, (base, route)) in order.enumerated() {
            try Task.checkCancellation()
            do {
                let r = try await exchange(method, path, base: base, body: body, auth: auth, maxBytes: maxBytes,
                                           firstAnswer: route == .main && order.count > 1 ? min(Self.mainTimeoutWithFallback, within) : within)
                RouteMemory.shared.answered(relay.rk, route: route)
                return r
            } catch let e as Unreachable {
                if route == .main && order.count > 1 { RouteMemory.shared.mainFailed(relay.rk) }
                lastError = RelayError("Cannot reach \(relay.name)\(order.count > 1 ? " (\(route == .main ? relay.url.host ?? "main" : "local"))" : ""): \(e.error.localizedDescription)")
                lastError?.network = (e.error as? URLError)?.code
                lastError?.waited = Int((ProcessInfo.processInfo.systemUptime - start).rounded())
                #if os(iOS)
                lastError?.description += Self.localNetworkHint(e.error)
                #endif
            } catch var e as RelayError {
                e.failedOver = i > 0
                throw e
            }
        }
        var e = lastError ?? RelayError("Cannot reach \(relay.name)")
        e.unreachable = true
        throw e
    }

    /// iOS says "offline" when the owner has not let the app use the local network.
    static func localNetworkHint(_ error: Error) -> String {
        guard (error as? URLError)?.code == .notConnectedToInternet else { return "" }
        return " If the relay is on your local network, look at Settings, Agent Sign, Local Network."
    }

    /// One call on one URL. A connection that breaks gets one more try, also when URLSession sent
    /// the same call again by itself and the relay refused the used nonce.
    private func exchange(_ method: String, _ path: String, base: URL, body: Data, auth: Bool, maxBytes: Int,
                          firstAnswer: TimeInterval) async throws -> SignedResponse {
        let end = ProcessInfo.processInfo.systemUptime + Self.totalTimeout
        func once() async throws -> SignedResponse {
            let left = end - ProcessInfo.processInfo.systemUptime
            return try await send(method, path, base: base, body: body, auth: auth, maxBytes: maxBytes,
                                  firstAnswer: min(firstAnswer, left), total: left)
        }
        do {
            return try await once()
        } catch let e as Unreachable where e.brokenConnection && auth { // the one-time pairing code is sent only once
            // A pooled connection that the other side closed breaks at the first use.
        } catch let e as RelayError where e.usedNonce && auth {
        }
        do { return try await once() } catch var e as RelayError {
            e.resent = true
            throw e
        }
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

    private func send(_ method: String, _ path: String, base: URL, body: Data, auth: Bool, maxBytes: Int,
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
        if auth {
            // A fresh time and nonce for each try: the relay refuses a nonce it has seen.
            let time = Int(Date().timeIntervalSince1970)
            let nonce = Self.randomID(), version = Self.appVersion
            let sig = try signer.sign(Self.phoneAuthMessage(rk: relay.rk, method: method, path: fullPath, time: time,
                                                            nonce: nonce, version: version, body: body))
            req.setValue(String(time), forHTTPHeaderField: "Agent-Sign-Time")
            req.setValue(nonce, forHTTPHeaderField: "Agent-Sign-Nonce")
            req.setValue(version, forHTTPHeaderField: "Agent-Sign-Version")
            req.setValue(sig.base64EncodedString(), forHTTPHeaderField: "Agent-Sign-Auth")
        }
        let (data, resp, resent): (Data, URLResponse, Bool)
        do {
            (data, resp, resent) = try await transport.load(req, firstAnswer: firstAnswer, total: total, maxBytes: maxBytes)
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
        if let date = http.value(forHTTPHeaderField: "Date").flatMap(Self.httpDate.date(from:)) {
            RouteMemory.shared.clock(relay.rk, ahead: Date().timeIntervalSince(date))
        }
        // The status is not signed, so a signed error stays an error with any status.
        struct E: Decodable {
            var error: String?
            var present = false
            var protocolNumber: Int?
            enum K: String, CodingKey { case error, protocolNumber = "protocol" }
            init(from d: Decoder) throws {
                let c = try d.container(keyedBy: K.self)
                present = c.contains(.error)
                error = try? c.decode(String.self, forKey: .error)
                protocolNumber = try? c.decode(Int.self, forKey: .protocolNumber)
            }
        }
        let failure = try? JSONDecoder().decode(E.self, from: data)
        guard (200..<300).contains(http.statusCode), failure?.present == false else {
            // A newer relay can refuse the signature of an old app. The owner needs the cause. Every
            // other error says its own cause: a wrong clock, a bad code, updates that are off.
            if failure?.error == "unauthorized", let n = failure?.protocolNumber, n > Self.protocolNumber {
                throw RelayError(Self.newerText(relay.name), status: http.statusCode)
            }
            var e = RelayError(failure?.error ?? "HTTP \(http.statusCode)", status: http.statusCode,
                               current: http.statusCode == 409 ? try? signed.request() : nil)
            e.usedNonce = resent && http.statusCode == 401
            throw e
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
    private var ahead: [String: TimeInterval] = [:]

    func clock(_ rk: String, ahead s: TimeInterval) { lock.withLock { ahead[rk] = s } }
    func clockAhead(_ rk: String) -> TimeInterval? { lock.withLock { ahead[rk] } }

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
        ahead = [:]
    }
}
