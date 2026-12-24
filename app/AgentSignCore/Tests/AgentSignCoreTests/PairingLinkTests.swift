import Foundation
import XCTest
@testable import AgentSignCore

/// What the app and the desk accept as a pairing link.
final class PairingLinkTests: XCTestCase {
    func link(url: String, scheme: String = "agentsign") -> String {
        var c = URLComponents()
        c.scheme = scheme
        c.host = "pair"
        c.queryItems = [.init(name: "v", value: "1"), .init(name: "name", value: "vm"), .init(name: "url", value: url),
                        .init(name: "key", value: Data(repeating: 1, count: 32).base64URL),
                        .init(name: "code", value: Data(repeating: 2, count: 16).base64URL)]
        return c.string!
    }

    func testPairingURLShowsItsRealHost() throws {
        for ok in ["https://signer.example.com", "https://signer.example.com:8443", "https://signer.example.com/base/"] {
            XCTAssertEqual(try PairingLink(link(url: ok)).url.absoluteString, ok)
        }
        for bad in ["https://signer.example.com:443@evil.test/", "https://signer.example.com@evil.test", "https://@evil.test",
                    "https://evil.test/?signer.example.com", "https://evil.test/#signer.example.com", "https://evil.test?", "https://evil.test#"] {
            XCTAssertThrowsError(try PairingLink(link(url: bad)), bad)
        }
    }

    func testPairingLinkTakesTheAppsOwnScheme() throws {
        let info: [String: Any] = ["CFBundleURLTypes": [["CFBundleURLSchemes": ["mysign"]]]]
        let schemes = PairingLink.appSchemes(info)
        XCTAssertEqual(schemes, ["mysign"])
        XCTAssertNoThrow(try PairingLink(link(url: "https://a.b", scheme: "mysign"), schemes: schemes))
        XCTAssertNoThrow(try PairingLink(link(url: "https://a.b"), schemes: schemes))
        XCTAssertThrowsError(try PairingLink(link(url: "https://a.b", scheme: "other"), schemes: schemes))
        XCTAssertThrowsError(try PairingLink(link(url: "https://a.b", scheme: "mysign")))
        XCTAssertEqual(PairingLink.appSchemes(nil), [])
    }
}
