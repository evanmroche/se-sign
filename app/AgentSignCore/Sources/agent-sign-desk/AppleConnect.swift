#if os(macOS)
import AgentSignCore
import CryptoKit
import Foundation

/// The desk's questions to App Store Connect. It can only read, and only the paths in `allowed`:
/// nothing here can submit an app, or change anything.
struct AppleConnect {
    /// One call. A test gives another one. It throws when Apple cannot be reached.
    var load: (URLRequest) async throws -> (Data, URLResponse) = { try await AppleConnect.session.data(for: $0) }

    struct Refused: Error { var status: Int }

    /// It follows no redirect: a redirect would take the token to another place.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 60
        return URLSession(configuration: c, delegate: NoRedirect(), delegateQueue: nil)
    }()

    static func allowed(_ path: String) -> Bool {
        path.range(of: #"\A/v1/(apps/[0-9]+|builds|buildUploads/[A-Za-z0-9-]+)(\?[A-Za-z0-9\[\]=&.,]*)?\z"#, options: .regularExpression) != nil
    }

    func get(_ path: String, token: String) async throws -> Data {
        let encoded = path.replacingOccurrences(of: "[", with: "%5B").replacingOccurrences(of: "]", with: "%5D")
        guard Self.allowed(path), let url = URL(string: "https://api.appstoreconnect.apple.com" + encoded) else { throw Refused(status: 0) }
        var r = URLRequest(url: url)
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, answer) = try await load(r)
        let status = (answer as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Refused(status: status) }
        return data
    }

    // MARK: The token

    static let tokenTime: TimeInterval = 20 * 60

    /// A token for these GET calls only, for at most 20 minutes.
    static func token(_ key: P256.Signing.PrivateKey, id: String, issuer: String, paths: [String], now: Date) throws -> String {
        let at = Int(now.timeIntervalSince1970)
        let head: [String: Any] = ["alg": "ES256", "kid": id, "typ": "JWT"]
        let body: [String: Any] = ["iss": issuer, "iat": at, "exp": at + Int(tokenTime), "aud": "appstoreconnect-v1", "scope": paths.map { "GET \($0)" }]
        let text = try [head, body].map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]).base64URL }.joined(separator: ".")
        return try "\(text).\(key.signature(for: Data(text.utf8)).rawRepresentation.base64URL)"
    }

    // MARK: One upload

    /// Where Apple says how an upload goes: the upload itself, when its ID is known, then the build.
    static func paths(_ u: FleetPlan.Upload, app: String) -> [String] {
        (u.id.map { ["/v1/buildUploads/\($0)?include=build"] } ?? [])
            + ["/v1/builds?filter[app]=\(app)&filter[version]=\(u.number)&filter[preReleaseVersion.version]=\(u.release)"]
    }

    /// What Apple says about an upload.
    func ask(_ paths: [String], token: String) async -> FleetPlan.Outcome {
        for path in paths {
            do { return Self.read(try await get(path, token: token)) } catch let e as Refused {
                // The script can give an ID that is not the one of the upload.
                if e.status == 404 { continue }
                if e.status == 429 || e.status >= 500 { return .waiting("Cannot reach Apple", .noAnswer) }
                // This key may not read: the iPhone says when it has the version.
                UpdateWorker.log("App Store Connect gives no answer about the upload (HTTP \(e.status))")
                return .inTestFlight(nil)
            } catch { return .waiting("Cannot reach Apple", .noAnswer) }
        }
        return .processing
    }

    /// Reads the answer to one of `paths`.
    static func read(_ d: Data) -> FleetPlan.Outcome {
        struct Detail: Decodable { var code: String?; var description: String? }
        struct State: Decodable { var state: String?; var errors: [Detail]? }
        struct Attributes: Decodable { var state: State?; var processingState: String?; var expirationDate: String? }
        struct Item: Decodable { var type: String; var attributes: Attributes? }
        struct One: Decodable { var data: Item; var included: [Item]? }
        struct Many: Decodable { var data: [Item] }
        let one = try? JSONDecoder().decode(One.self, from: d)
        let items = one.map { [$0.data] + ($0.included ?? []) } ?? (try? JSONDecoder().decode(Many.self, from: d))?.data ?? []
        func refused(_ why: String?) -> FleetPlan.Outcome {
            .stopped(.needsYou, "Apple refused the version" + (why.map { ": \($0)" } ?? ""), next: "Look at App Store Connect. Then choose Retry", .refused)
        }
        if let s = items.first(where: { $0.type == "buildUploads" })?.attributes?.state, s.state == "FAILED" {
            return refused(s.errors?.first.flatMap { $0.description ?? $0.code })
        }
        let build = items.first { $0.type == "builds" }?.attributes
        switch build?.processingState {
        case "VALID": return .inTestFlight(build?.expirationDate.flatMap(date))
        case "INVALID", "FAILED": return refused(nil)
        default: return .processing
        }
    }

    /// Apple writes a date with an offset, and at times with parts of a second.
    private static func date(_ s: String) -> Date? {
        let f = ISO8601DateFormatter()
        if let d = f.date(from: s) { return d }
        f.formatOptions.insert(.withFractionalSeconds)
        return f.date(from: s)
    }
}
#endif
