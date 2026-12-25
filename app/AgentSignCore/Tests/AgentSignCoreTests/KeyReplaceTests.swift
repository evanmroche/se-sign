import Foundation
import Security
import XCTest
@testable import AgentSignCore

/// A failed creation or keychain read must not cost the owner a key.
final class KeyReplaceTests: XCTestCase {
    /// The keys in the keychain, with their tags. Like the real one, it can hold two with one tag.
    var items: [(tag: Data, key: SecKey)] = []
    /// Whether the keychain refuses to delete the key with this ID.
    var refusesDelete: (Data?) -> Bool = { _ in false }

    static func label(_ k: SecKey) -> Data { (SecKeyCopyAttributes(k) as! [String: Any])[kSecAttrApplicationLabel as String] as! Data }

    /// Apple's keychain takes a Secure Enclave key only from a signed app. A package test gets
    /// -34018, on a Mac and in the simulator, so software keys in memory stand in.
    override func setUpWithError() throws {
        Store.testDefaults = try XCTUnwrap(MemoryDefaults(suiteName: nil))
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
                : found.map { [kSecAttrApplicationTag as String: $0.tag, kSecAttrApplicationLabel as String: Self.label($0.key)] } as CFTypeRef
            return errSecSuccess
        }
        Keys.deleteItem = { [unowned self] q in
            let q = q as! [String: Any], t = tag(q), l = q[kSecAttrApplicationLabel as String] as? Data, before = items.count
            if refusesDelete(l) { return errSecInteractionNotAllowed }
            items.removeAll { $0.tag == t && (l == nil || Self.label($0.key) == l) }
            return items.count == before ? errSecItemNotFound : errSecSuccess
        }
        #endif
    }

    override func tearDown() {
        Store.testDefaults = nil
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
        XCTAssertEqual(try Keys.allTags().filter { String(decoding: $0, as: UTF8.self).contains("git-replace") }, [k.tag])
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

    /// The new key comes first, and the old one goes by its own ID.
    func testTheOldKeyGoesLast() throws {
        let k = try XCTUnwrap(PhoneKey(name: "git-order"))
        try Keys.create(k)
        let old = items[0].key
        var before: [Data] = []
        refusesDelete = { [unowned self] in
            before.append($0 ?? Data())
            XCTAssertEqual(items.count, 2, "both are there when the old one goes")
            return false
        }
        try Keys.create(k)
        XCTAssertEqual(before, [Self.label(old)])
        XCTAssertEqual(items.count, 1)
        XCTAssertNotEqual(Self.label(items[0].key), Self.label(old))
        XCTAssertEqual(Store.replacedKeys, [:])
    }

    func testAnOldKeyThatStaysKeepsWorking() throws {
        let k = try XCTUnwrap(PhoneKey(name: "git-stays"))
        try Keys.create(k)
        let old = Self.label(items[0].key)
        refusesDelete = { $0 == old }
        XCTAssertThrowsError(try Keys.create(k))
        XCTAssertEqual(items.map { Self.label($0.key) }, [old], "the new one went again")
        XCTAssertEqual(Store.replacedKeys, [:])
    }

    /// The app ended between the two steps of a replacement.
    func testTheNextStartFinishesAReplacement() throws {
        let k = try XCTUnwrap(PhoneKey(name: "git-crash"))
        try Keys.create(k)
        let old = Self.label(items[0].key)
        // Before the new key was there: the only key stays.
        Store.replacedKeys = [k.raw: old]
        Keys.finishReplacing()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(Store.replacedKeys, [:])
        // After it: the old one goes.
        XCTAssertNotNil(Keys.createRandomKey([kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecPrivateKeyAttrs as String: [kSecAttrIsPermanent as String: true, kSecAttrApplicationTag as String: k.tag,
                                            kSecAttrAccessControl as String: "x"] as [String: Any]] as CFDictionary, nil))
        XCTAssertEqual(items.count, 2)
        Store.replacedKeys = [k.raw: old]
        // A keychain that cannot be read says nothing, so the record stays.
        let copy = Keys.copyMatching
        Keys.copyMatching = { _, _ in errSecInteractionNotAllowed }
        Keys.finishReplacing()
        XCTAssertThrowsError(try Keys.health())
        Keys.copyMatching = copy
        XCTAssertEqual(Store.replacedKeys, [k.raw: old])
        Keys.finishReplacing()
        XCTAssertEqual(items.count, 1)
        XCTAssertNotEqual(Self.label(items[0].key), old)
        XCTAssertEqual(Store.replacedKeys, [:])
    }

    func testWhatGuardsAKey() {
        func read(_ change: (inout [String: Any]) -> Void) -> KeyProtection {
            var a: [String: Any] = [kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave as String,
                                    kSecAttrAccessControl as String: "<SecAccessControlRef: akpu;od(cbio(pbioc(x)));odel(true)>"]
            change(&a)
            return Keys.protection(a)
        }
        XCTAssertEqual(read { _ in }, KeyProtection())
        XCTAssertTrue(read { $0[kSecAttrTokenID as String] = nil }.leaves)
        XCTAssertTrue(read { $0[kSecAttrSynchronizable as String] = true }.canSync)
        XCTAssertTrue(read { $0[kSecAttrAccessControl as String] = "<SecAccessControlRef: ak>" }.canSync)
        XCTAssertEqual(read { $0[kSecAttrAccessControl as String] = "<SecAccessControlRef: akpu>" }.needs, .nothing)
        XCTAssertNil(read { $0[kSecAttrAccessControl as String] = nil }.needs)
        typealias E = PhoneKeys.Entry
        XCTAssertEqual(E(key: .login, protection: KeyProtection(needs: .nothing)).state, .unsafe)
        XCTAssertEqual(E(key: .transport, protection: KeyProtection(needs: .nothing)).state, .works)
        XCTAssertEqual(E(key: .login, protection: KeyProtection(needs: nil)).state, .works, "not known is no alarm")
        XCTAssertEqual(E(key: .login, isDead: true).state, .dead)
        XCTAssertEqual(E(key: .login, protection: nil, isDead: true).state, .missing)
    }
}
