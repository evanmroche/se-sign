import Foundation
import Security
import XCTest
@testable import AgentSignCore

/// A failed creation or keychain read must not cost the owner a key.
final class KeyReplaceTests: XCTestCase {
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
        Keys.createRandomKey = { _, e in _ = make([:] as CFDictionary, e); return nil }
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
