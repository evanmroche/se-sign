import Foundation
import Security
import XCTest
@testable import AgentSignCore

/// A failed creation or keychain read must not cost the owner a key.
final class KeyReplaceTests: XCTestCase {
    /// The keys in the keychain, with their tags. Like the real one, it can hold two with one tag.
    var items: [(tag: Data, key: SecKey)] = []

    /// Apple's keychain takes a Secure Enclave key only from a signed app. A package test gets
    /// -34018, on a Mac and in the simulator, so software keys in memory stand in.
    override func setUpWithError() throws {
        #if os(macOS) || os(iOS)
        func tag(_ q: [String: Any]) -> Data? { q[kSecAttrApplicationTag as String] as? Data }
        Keys.createRandomKey = { [unowned self] q, e in
            var a = q as! [String: Any]
            guard var priv = a[kSecPrivateKeyAttrs as String] as? [String: Any], let t = tag(priv) else {
                XCTFail("a key without a tag")
                return nil
            }
            XCTAssertEqual(a.removeValue(forKey: kSecAttrTokenID as String) as? String, kSecAttrTokenIDSecureEnclave as String)
            XCTAssertNotNil(priv.removeValue(forKey: kSecAttrAccessControl as String))
            XCTAssertEqual(priv[kSecAttrIsPermanent as String] as? Bool, true)
            priv[kSecAttrIsPermanent as String] = false
            a[kSecPrivateKeyAttrs as String] = priv
            guard let k = SecKeyCreateRandomKey(a as CFDictionary, e) else { return nil }
            items.append((t, k))
            return k
        }
        Keys.copyMatching = { [unowned self] q, out in
            let q = q as! [String: Any]
            let found = items.filter { tag(q) == nil || $0.tag == tag(q) }
            guard let first = found.first else { return errSecItemNotFound }
            out?.pointee = q[kSecReturnRef as String] as? Bool == true ? first.key
                : found.map { [kSecAttrApplicationTag as String: $0.tag] } as CFTypeRef
            return errSecSuccess
        }
        Keys.deleteItem = { [unowned self] q in
            let t = tag(q as! [String: Any]), before = items.count
            items.removeAll { $0.tag == t }
            return items.count == before ? errSecItemNotFound : errSecSuccess
        }
        #endif
    }

    override func tearDown() {
        Keys.createRandomKey = SecKeyCreateRandomKey
        Keys.copyMatching = SecItemCopyMatching
        Keys.deleteItem = SecItemDelete
    }

    func testFailedReplaceKeepsTheOldKey() throws {
        let k = try XCTUnwrap(PhoneKey(name: "git-replace"))
        defer { Keys.delete(k) }
        XCTAssertFalse(Keys.exists(k))
        try Keys.create(k)
        let old = try XCTUnwrap(Keys.publicPoint(k))
        XCTAssertThrowsError(try Keys.create(k, replacing: false))
        XCTAssertEqual(Keys.publicPoint(k), old)

        let make = Keys.createRandomKey
        defer { Keys.createRandomKey = make }
        Keys.createRandomKey = { _, e in
            e?.pointee = .passRetained(CFErrorCreate(nil, kCFErrorDomainOSStatus, Int(errSecInteractionNotAllowed), nil))
            return nil
        }
        XCTAssertThrowsError(try Keys.create(k))
        XCTAssertEqual(Keys.publicPoint(k), old)

        Keys.createRandomKey = make
        try Keys.create(k)
        XCTAssertNotEqual(try XCTUnwrap(Keys.publicPoint(k)), old)
        XCTAssertEqual(Keys.allTags().filter { String(decoding: $0, as: UTF8.self).contains("git-replace") }, [k.tag])
    }

    func testUnreadableKeychainIsNotAMissingKey() throws {
        let k = try XCTUnwrap(PhoneKey(name: "git-unreadable"))
        defer { Keys.delete(k) }
        try Keys.create(k)
        let old = try XCTUnwrap(Keys.publicPoint(k))
        let copy = Keys.copyMatching
        defer { Keys.copyMatching = copy }
        Keys.copyMatching = { _, _ in errSecInteractionNotAllowed }
        XCTAssertTrue(Keys.exists(k))
        XCTAssertThrowsError(try Keys.create(k))
        Keys.copyMatching = copy
        XCTAssertEqual(Keys.publicPoint(k), old)
    }
}
