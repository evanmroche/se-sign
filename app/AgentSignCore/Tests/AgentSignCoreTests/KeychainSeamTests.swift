import Foundation
import Security
import XCTest
@testable import AgentSignCore

/// A test that replaces the keychain must never read or delete in the real one.
final class KeychainSeamTests: XCTestCase {
    func testDeleteUsesTheReplacedKeychain() {
        let delete = Keys.deleteItem
        defer { Keys.deleteItem = delete }
        var tags: [Data?] = []
        Keys.deleteItem = { q in
            tags.append((q as! [String: Any])[kSecAttrApplicationTag as String] as? Data)
            return errSecInteractionNotAllowed
        }
        XCTAssertFalse(Keys.delete(.login))
        XCTAssertEqual(tags, [PhoneKey.login.tag])
    }
}
