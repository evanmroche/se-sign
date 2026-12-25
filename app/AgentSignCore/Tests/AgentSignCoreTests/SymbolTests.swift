import Foundation
import XCTest
@testable import AgentSignCore
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// A symbol name that does not exist draws nothing and gives no error.
final class SymbolTests: XCTestCase {
    #if canImport(AppKit) || canImport(UIKit)
    func loads(_ name: String) -> Bool {
        #if canImport(AppKit)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil
        #else
        return UIImage(systemName: name) != nil
        #endif
    }

    func testEverySymbolLoads() {
        XCTAssertFalse(loads("no.such.symbol"))
        for s in Symbols.allCases { XCTAssertTrue(loads(s.rawValue), s.rawValue) }
    }
    #endif

    #if os(macOS)
    /// This Mac can be newer than the oldest one that the app runs on. The system has a list that
    /// says in which release each symbol came.
    func testEverySymbolIsOldEnough() throws {
        let path = "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/name_availability.plist"
        guard let data = FileManager.default.contents(atPath: path) else { throw XCTSkip("no list on this Mac") }
        let list = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let symbols = try XCTUnwrap(list["symbols"] as? [String: String])
        let releases = try XCTUnwrap(list["year_to_release"] as? [String: [String: String]])

        func isIn(_ name: String, _ system: String, _ version: String) -> Bool {
            guard let year = symbols[name], let first = releases[year]?[system] else { return false }
            return first.compare(version, options: .numeric) != .orderedDescending
        }
        XCTAssertFalse(isIn("key.card", "iOS", "17.0"), "it came with iOS 18")
        for s in Symbols.allCases {
            XCTAssertTrue(isIn(s.rawValue, "iOS", "17.0"), "\(s.rawValue) on iOS 17")
            XCTAssertTrue(isIn(s.rawValue, "macOS", "14.0"), "\(s.rawValue) on macOS 14")
        }
    }
    #endif

    #if canImport(SwiftUI)
    func testADrawnNameDoesNotBreakAtItsHyphen() {
        XCTAssertEqual(Theme.drawnName("build-vm-2"), "build\u{2011}vm\u{2011}2")
        XCTAssertEqual(Theme.drawnName("web_01"), "web_01")
        // A long name breaks after a hyphen, and not inside its number. Short names beside it stay whole.
        XCTAssertEqual(Theme.drawnName("a-b night-shift-of-0001"), "a\u{2011}b night\u{2011}\u{200B}shift\u{2011}\u{200B}of\u{2011}\u{200B}0001")
    }
    #endif
}
