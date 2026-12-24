import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// The desk's offline fallback (design: "Offline fallback"): a call that cannot reach the main
/// URL goes again to the relay's loopback URL. A stub network stands in for both.
final class FallbackTests: XCTestCase {
    /// Answers for the stub network, by host. A nil answer is a connection failure.
    final class Stub: URLProtocol {
        struct Answer { var status: Int; var body: Data; var sign: Bool = true }
        nonisolated(unsafe) static var answers: [String: Answer] = [:]
        nonisolated(unsafe) static var hosts: [String] = []
        nonisolated(unsafe) static var timeouts: [TimeInterval] = []
        nonisolated(unsafe) static var key = Curve25519.Signing.PrivateKey()
        static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let host = request.url?.host ?? ""
            Self.lock.lock()
            Self.hosts.append(host)
            Self.timeouts.append(request.timeoutInterval)
            let a = Self.answers[host]
            Self.lock.unlock()
            guard let a else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            var headers: [String: String] = [:]
            if a.sign {
                let path = request.url?.path ?? ""
                let sig = try! Self.key.signature(for: Data("agent-sign-relay-v1\n\(path)\n".utf8) + a.body)
                headers["Agent-Sign-Signature"] = sig.base64EncodedString()
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: a.status, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: a.body)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    struct SoftSigner: TransportSigner {
        let key = P256.Signing.PrivateKey()
        var publicPoint: Data? { key.publicKey.x963Representation }
        func sign(_ data: Data) throws -> Data { try key.signature(for: data).derRepresentation }
    }

    let main = "mac.example.ts.net"
    let empty = Data(#"{"requests":[]}"#.utf8)
    var session: URLSession!
    var relay: Relay!

    override func setUp() {
        Stub.lock.lock()
        Stub.answers = [:]
        Stub.hosts = []
        Stub.timeouts = []
        Stub.key = Curve25519.Signing.PrivateKey()
        Stub.lock.unlock()
        RelayClient.resetRoutes()
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [Stub.self]
        session = URLSession(configuration: c)
        relay = Relay(name: "mac", url: URL(string: "https://\(main):8443")!, key: Stub.key.publicKey.rawRepresentation.base64URL)
        relay.localURL = URL(string: "http://127.0.0.1:7443")!
    }

    func client(useLocal: Bool = true) -> RelayClient {
        RelayClient(relay: relay, signer: SoftSigner(), session: session, useLocal: useLocal)
    }

    func testMainFirstWhenItAnswers() async throws {
        Stub.answers = [main: .init(status: 200, body: empty), "127.0.0.1": .init(status: 200, body: empty)]
        _ = try await client().pending()
        XCTAssertEqual(Stub.hosts, [main])
        XCTAssertEqual(Stub.timeouts, [RelayClient.mainTimeoutWithFallback])
        XCTAssertEqual(RelayClient.lastRoute(relay.rk), .main)
    }

    func testFallsBackToLocalThenSkipsMain() async throws {
        Stub.answers = ["127.0.0.1": .init(status: 200, body: empty)]
        _ = try await client().pending()
        XCTAssertEqual(Stub.hosts, [main, "127.0.0.1"])
        XCTAssertEqual(RelayClient.lastRoute(relay.rk), .local)
        // The next call skips the main URL that just failed.
        _ = try await client().pending()
        XCTAssertEqual(Stub.hosts, [main, "127.0.0.1", "127.0.0.1"])
        // When the skip window is over, the main URL is tried first again.
        XCTAssertEqual(client().routes(now: Date().addingTimeInterval(RelayClient.skipFirst + 1)).map(\.1), [.main, .local])
    }

    func testMainComesBackAfterSkip() async throws {
        Stub.answers = ["127.0.0.1": .init(status: 200, body: empty)]
        _ = try await client().pending()
        // Local fails now, main works: the client tries local, then main, and main clears the skip.
        Stub.answers = [main: .init(status: 200, body: empty)]
        _ = try await client().pending()
        XCTAssertEqual(Array(Stub.hosts.suffix(2)), ["127.0.0.1", main])
        XCTAssertEqual(client().routes().map(\.1), [.main, .local])
    }

    func testNoFallbackWithoutUseLocal() async throws {
        Stub.answers = ["127.0.0.1": .init(status: 200, body: empty)]
        do {
            _ = try await client(useLocal: false).pending()
            XCTFail("reached the relay without the main URL")
        } catch let e as RelayError {
            XCTAssertTrue(e.description.hasPrefix("Cannot reach mac:"), e.description)
            XCTAssertTrue(e.unreachable)
            XCTAssertNil(e.status)
        }
        XCTAssertEqual(Stub.hosts, [main])
        XCTAssertNotEqual(Stub.timeouts, [RelayClient.mainTimeoutWithFallback])
    }

    func testSignedErrorDoesNotFailOver() async throws {
        Stub.answers = [main: .init(status: 403, body: Data(#"{"error":"source address not allowed"}"#.utf8)),
                        "127.0.0.1": .init(status: 200, body: empty)]
        do {
            _ = try await client().pending()
            XCTFail("a signed error was not the answer")
        } catch let e as RelayError {
            XCTAssertEqual(e.status, 403)
            XCTAssertFalse(e.failedOver)
        }
        XCTAssertEqual(Stub.hosts, [main])
    }

    func testUnsignedAnswerDoesNotFailOver() async throws {
        Stub.answers = [main: .init(status: 200, body: empty, sign: false), "127.0.0.1": .init(status: 200, body: empty)]
        do {
            _ = try await client().pending()
            XCTFail("accepted an unsigned answer")
        } catch let e as RelayError {
            XCTAssertTrue(e.description.contains("without a valid relay signature"), e.description)
        }
        XCTAssertEqual(Stub.hosts, [main])
    }

    func testLocalMustBeSignedByThePinnedKey() async throws {
        // Something else on the loopback port, with its own key.
        let other = Curve25519.Signing.PrivateKey()
        Stub.key = other
        Stub.answers = ["127.0.0.1": .init(status: 200, body: empty)]
        do {
            _ = try await client().pending()
            XCTFail("accepted an answer from another key")
        } catch let e as RelayError {
            XCTAssertTrue(e.description.contains("without a valid relay signature"), e.description)
        }
    }

    func testRetriedAnswerThatAlreadyWentThrough() async throws {
        // The main URL took the approval but its answer was lost: the local retry gets a 409
        // with the request approved. That is the outcome this call asked for.
        var r = SignRequest(id: "abc", relay: "mac", rk: relay.rk, state: "approved", created: 0, expires: 0,
                            key: "mac-git", publicKey: "", data: "")
        r.result = "c2ln"
        let body = try JSONEncoder().encode(r)
        Stub.answers = ["127.0.0.1": .init(status: 409, body: body)]
        let after = try await client().answer("abc", approve: true, signature: Data("sig".utf8))
        XCTAssertEqual(after.state, "approved")
        // A deny that finds the request approved is still an error.
        RelayClient.resetRoutes()
        do {
            _ = try await client().answer("abc", approve: false)
            XCTFail("a deny that found the request approved succeeded")
        } catch let e as RelayError {
            XCTAssertEqual(e.status, 409)
            XCTAssertTrue(e.failedOver)
        }
    }

    func testConflictWithoutFailoverStaysAnError() async throws {
        let r = SignRequest(id: "abc", relay: "mac", rk: relay.rk, state: "approved", created: 0, expires: 0,
                            key: "mac-git", publicKey: "", data: "")
        Stub.answers = [main: .init(status: 409, body: try JSONEncoder().encode(r))]
        do {
            _ = try await client().answer("abc", approve: true, signature: Data("sig".utf8))
            XCTFail("another device's approval counted as this one")
        } catch let e as RelayError {
            XCTAssertEqual(e.status, 409)
        }
    }

    func testBackoffGrowsToTheMax() {
        let rk = relay.rk
        let now = Date()
        var waits: [TimeInterval] = []
        var t = now
        for _ in 0..<6 {
            RouteMemory.shared.mainFailed(rk, now: t)
            var w: TimeInterval = 0
            while RouteMemory.shared.skipMain(rk, now: t.addingTimeInterval(w)) { w += 1 }
            waits.append(w)
            t = t.addingTimeInterval(w)
        }
        XCTAssertEqual(waits, [30, 60, 120, 240, 300, 300])
    }

    func testPairingLinkLocal() throws {
        let key = Data(repeating: 1, count: 32).base64URL
        let code = Data(repeating: 2, count: 16).base64URL
        let base = "agentsign://pair?v=1&name=mac&url=https%3A%2F%2Fmac.example.ts.net%3A8443&key=\(key)&code=\(code)"
        let l = try PairingLink(base + "&local=http%3A%2F%2F127.0.0.1%3A7443")
        XCTAssertEqual(l.local?.absoluteString, "http://127.0.0.1:7443")
        // The iPhone stores `relay`, which never carries the local URL.
        XCTAssertNil(l.relay.localURL)
        XCTAssertNil(try PairingLink(base).local)
        // An invalid local address is dropped, so the iPhone can still pair with the link.
        XCTAssertNil(try PairingLink(base + "&local=http%3A%2F%2Fevil.example%3A80").local)
    }

    func testCheckLocalURL() {
        for ok in ["http://127.0.0.1:7443", "http://127.0.0.1:7443/", "http://[::1]:7443"] {
            XCTAssertNoThrow(try Relay.checkLocalURL(ok), ok)
        }
        for bad in ["https://127.0.0.1:7443", "http://localhost:7443", "http://10.0.0.5:7443", "http://127.0.0.1",
                    "http://127.0.0.1:7443/x", "http://127.0.0.1:7443/?a=b", "http://u:p@127.0.0.1:7443", "127.0.0.1:7443",
                    "http://127.0.0.1:7443?", "HTTP://127.0.0.1:7443", "http://127.0.0.1:07443", "http://127.0.0.1:99999",
                    "http://127.0.0.%31:7443"] {
            XCTAssertThrowsError(try Relay.checkLocalURL(bad), bad)
        }
    }

    func testOldRelaysFileStillLoads() throws {
        let old = Data(#"[{"name":"mac","url":"https://mac.example.ts.net:8443","key":"\#(relay.key)","paired":0}]"#.utf8)
        let rs = try JSONDecoder().decode([Relay].self, from: old)
        XCTAssertNil(rs.first?.localURL)
        // Fields that this version no longer has are ignored, and a pairing is not lost.
        let more = Data(#"[{"name":"mac","url":"https://mac.example.ts.net:8443","key":"\#(relay.key)","paired":0,"device":"mac-desk","authV2":true,"authV2Since":7}]"#.utf8)
        let kept = try JSONDecoder().decode([Relay].self, from: more)
        XCTAssertEqual(kept.first?.rk, relay.rk)
        XCTAssertEqual(kept.first?.device, "mac-desk")
        let round = try JSONDecoder().decode([Relay].self, from: JSONEncoder().encode([relay!]))
        XCTAssertEqual(round.first?.localURL, relay.localURL)
    }

    func testProvesKey() async {
        // A signed 401 proves the key: a device that is not paired yet sends no secret.
        Stub.answers = [main: .init(status: 401, body: Data(#"{"error":"unknown device"}"#.utf8))]
        let ok = await client(useLocal: false).provesKey()
        XCTAssertTrue(ok)
        Stub.answers = [main: .init(status: 401, body: Data(#"{"error":"unknown device"}"#.utf8), sign: false)]
        let unsigned = await client(useLocal: false).provesKey()
        XCTAssertFalse(unsigned)
        Stub.answers = [:]
        let down = await client(useLocal: false).provesKey()
        XCTAssertFalse(down)
    }
}
