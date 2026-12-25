import Foundation
import LocalAuthentication
import Security
import XCTest
@testable import AgentSignCore

/// The parts under the controller: why a key did not sign, and the relay's clock.
final class SigningTroubleTests: XCTestCase {
    func testTheCauseOfAFailedSignature() {
        func why(_ domain: String, _ code: Int, _ biometry: LAError.Code? = nil) -> SignTrouble? {
            Keys.signTrouble(NSError(domain: domain, code: code), biometry: biometry)
        }
        XCTAssertEqual(why(LAErrorDomain, LAError.biometryLockout.rawValue), .lockout)
        XCTAssertEqual(why(LAErrorDomain, LAError.passcodeNotSet.rawValue), .notSetUp)
        XCTAssertEqual(why("CryptoTokenKit", -3), .keyDead)
        XCTAssertEqual(why(NSOSStatusErrorDomain, Int(errSecAuthFailed)), .keyDead)
        // "This key no longer works" only when Face ID itself works.
        XCTAssertEqual(why("CryptoTokenKit", -3, .biometryLockout), .lockout)
        XCTAssertEqual(why("CryptoTokenKit", -3, .biometryNotEnrolled), .notSetUp)
        XCTAssertNil(why("CryptoTokenKit", -3, .systemCancel))
        XCTAssertNil(why(LAErrorDomain, LAError.authenticationFailed.rawValue))
        XCTAssertNil(why(NSOSStatusErrorDomain, Int(errSecParam)))
    }

    /// The prompt belongs to the context, so the context must reach the key.
    func testTheKeyGetsTheContext() throws {
        let copy = Keys.copyMatching
        defer { Keys.copyMatching = copy }
        let key = try XCTUnwrap(SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256] as CFDictionary, nil))
        var contexts: [LAContext?] = []
        Keys.copyMatching = { q, out in
            contexts.append((q as! [String: Any])[kSecUseAuthenticationContext as String] as? LAContext)
            out?.pointee = key
            return errSecSuccess
        }
        let context = LAContext(), data = Data("x".utf8)
        let der = try Keys.signDER(.login, data, reason: "sign a commit", context: context)
        XCTAssertEqual(context.localizedReason, "sign a commit")
        XCTAssertTrue(contexts.last! === context)
        XCTAssertTrue(SecKeyVerifySignature(SecKeyCopyPublicKey(key)!, .ecdsaSignatureMessageX962SHA256, data as CFData, der as CFData, nil))
        _ = try Keys.sshSign(.login, data, context: context)
        XCTAssertTrue(contexts.last! === context)

        Keys.copyMatching = { _, _ in errSecItemNotFound }
        XCTAssertThrowsError(try Keys.signDER(.login, data)) { XCTAssertEqual(($0 as? KeyError)?.trouble, .keyMissing("login")) }
        // A keychain that cannot be read does not make the key look missing.
        Keys.copyMatching = { _, _ in errSecInteractionNotAllowed }
        XCTAssertThrowsError(try Keys.signDER(.login, data)) { XCTAssertNil(($0 as? KeyError)?.trouble) }
    }

    func testTheRelaysClockAndTheReasonOfNoAnswer() async throws {
        let device = FallbackTests.SoftSigner()
        let fake = try FakeRelay(device: device.key.publicKey)
        defer { fake.stop(); RelayClient.resetRoutes() }
        RelayClient.resetRoutes()
        let body = #"{"requests":[]}"#
        func reply(_ signature: String?, _ date: String) { fake.handler = { _ in .raw(200, body, signature: signature, headers: ["Date": date]) } }
        let client = RelayClient(relay: fake.relay, signer: device)
        reply(nil, "Thu, 01 Jan 1970 00:00:00 GMT")
        _ = try? await client.pending()
        XCTAssertNil(RelayClient.clockAhead(fake.relay.rk), "the relay did not sign this answer")
        reply(fake.signature("/v1/requests", body), "Thu, 01 Jan 1970 00:00:00 GMT")
        _ = try await client.pending()
        XCTAssertEqual(try XCTUnwrap(RelayClient.clockAhead(fake.relay.rk)), Date().timeIntervalSince1970, accuracy: 5)

        fake.handler = { _ in .silent }
        do {
            _ = try await client.fetch("abc", within: 1)
            XCTFail("no error")
        } catch let e as RelayError {
            XCTAssertEqual(RelayTrouble(e, relay: "vm"), .noAnswer(after: 1))
        }
    }
}
