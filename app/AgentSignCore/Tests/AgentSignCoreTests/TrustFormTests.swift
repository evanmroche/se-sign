import XCTest
@testable import AgentSignCore

/// What the sheet "Trust this host key" fills in, and when its button works.
final class TrustFormTests: XCTestCase {
    private func key(knownAs: [String] = [], pins: [String: String] = ["SHA256:other": "web-01"]) -> HostKeyToTrust {
        HostKeyToTrust(fingerprint: "SHA256:abc", relay: "build-vm", claimed: Claim("db-02"), knownAs: knownAs, pins: pins)
    }

    /// A relay chooses the host in the command, so that name never gets into the field.
    func testOnlyANameOfThisMacIsFilledIn() {
        XCTAssertEqual(key().firstName, "")
        XCTAssertEqual(key(knownAs: ["db-03"]).firstName, "db-03")
        XCTAssertEqual(key(knownAs: ["web-01", "[db-03]:2222", "web-0l", "db-03"]).firstName, "db-03", "used, not a name, or like another one")
        XCTAssertEqual(key(knownAs: ["WEB-01."]).firstName, "")
    }

    /// The old name of this same key is no other key.
    func testItsOwnPinIsNoSecondKey() {
        XCTAssertEqual(key(knownAs: ["db-02"], pins: ["SHA256:abc": "db-02"]).firstName, "db-02")
    }

    func testAnotherFingerprintTurnsTheButtonOff() {
        XCTAssertFalse(key().mayTrust(""))
        XCTAssertFalse(key().mayTrust("a b"))
        XCTAssertTrue(key().mayTrust("db-02"))
        XCTAssertTrue(key().mayTrust("db-02", pasted: "256 SHA256:abc root@db-02 (ED25519)"))
        XCTAssertFalse(key().mayTrust("db-02", pasted: "SHA256:abd"))
        XCTAssertTrue(key().mayTrust("web-0l"), "a warning, and the owner decides")
    }

    /// Only a login to a host that nobody trusts yet offers it.
    func testOnlyAnUnknownHost() {
        var v = Review(method: "login", status: .approvable, kindLabel: "", icon: "", verb: "", title: "", rows: [], body: [], unknownHostKey: nil, relayName: "build-vm")
        func offers(_ host: LoginFacts.Host) -> Bool {
            v.facts = .login(LoginFacts(host: host, fingerprint: "SHA256:abc", account: "root", extra: nil, service: "ssh-connection", isCertificate: false,
                                        namesHostKey: true, forwarded: false, pin: nil))
            return HostKeyToTrust(v, pins: [:]) != nil
        }
        XCTAssertTrue(offers(.unknown))
        XCTAssertFalse(offers(.trusted("web-01")))
        XCTAssertFalse(offers(.differentKey(name: "web-01", trusted: ["SHA256:x"])))
        _ = offers(.unknown)
        v.refuse(.hostSignature)
        XCTAssertNil(HostKeyToTrust(v, pins: [:]))
    }
}
