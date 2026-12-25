#if os(macOS)
import CryptoKit
import LocalAuthentication
import Security
import XCTest
@testable import AgentSignCore

/// An error of the system prints all of its user info. The owner must see only its short text.
final class SystemErrorTests: XCTestCase {
    /// The real Secure Enclave. The context allows no prompt, so nothing shows on the screen.
    func testARefusedMacSignatureHasAShortText() throws {
        guard SecureEnclave.isAvailable else { throw XCTSkip("no Secure Enclave") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("enclave-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = DeskStore(dir: dir)
        do { try store.makeEnclaveKey("mac-git", allowPassword: true) } catch { throw XCTSkip("no guarded key here: \(error)") }
        for invalid in [false, true] {
            let ctx = LAContext()
            ctx.interactionNotAllowed = true
            if invalid { ctx.invalidate() }
            XCTAssertThrowsError(try store.enclaveSign("mac-git", Data("x".utf8), reason: "test", context: ctx)) {
                XCTAssertFalse("\($0)".contains("UserInfo"), "\($0)")
                XCTAssertFalse("\($0)".isEmpty)
            }
        }
    }

    func testAFailedKeyCreationHasAShortText() throws {
        let (copy, make) = (Keys.copyMatching, Keys.createRandomKey)
        defer { (Keys.copyMatching, Keys.createRandomKey) = (copy, make) }
        Keys.copyMatching = { _, _ in errSecItemNotFound }
        Keys.createRandomKey = { _, e in
            let info = [NSLocalizedDescriptionKey: "No passcode is set."] as CFDictionary
            e?.pointee = Unmanaged.passRetained(CFErrorCreate(nil, NSOSStatusErrorDomain as CFString, -1, info))
            return nil
        }
        XCTAssertThrowsError(try Keys.create(.login)) { XCTAssertEqual("\($0)", "No passcode is set.") }
        // iOS can also fail and set no error.
        Keys.createRandomKey = { _, _ in nil }
        XCTAssertThrowsError(try Keys.create(.login)) { XCTAssertEqual("\($0)", "The keychain did not make the key.") }
    }

    func testACancelKeepsItsMark() {
        let cancel = KeyError(system: LAError(.userCancel), canceledText: "Canceled.")
        XCTAssertTrue(cancel.canceled)
        XCTAssertEqual(cancel.description, "Canceled.")
        XCTAssertFalse(KeyError(system: LAError(.authenticationFailed), canceledText: "Canceled.").canceled)
    }
}
#endif
