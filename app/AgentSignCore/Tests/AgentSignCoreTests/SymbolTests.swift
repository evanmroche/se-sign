import Foundation
import XCTest
@testable import AgentSignCore
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
#if canImport(SwiftUI)
import SwiftUI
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
        for s in Symbols.allCases where !s.isOwn { XCTAssertTrue(loads(s.rawValue), s.rawValue) }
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
        for s in Symbols.allCases where !s.isOwn {
            XCTAssertTrue(isIn(s.rawValue, "iOS", "17.0"), "\(s.rawValue) on iOS 17")
            XCTAssertTrue(isIn(s.rawValue, "macOS", "14.0"), "\(s.rawValue) on macOS 14")
        }
    }
    #endif

    #if canImport(SwiftUI)
    private let own = Symbols.allCases.filter(\.isOwn)

    /// Our shapes stay on the grid of SF Symbols, so they look as large as the others and fit the slot.
    func testEveryOwnShapeIsOnTheGrid() {
        XCTAssertFalse(own.isEmpty)
        for s in own {
            for bold in [false, true] {
                let ink = Glyph(s, size: 100, bold: bold).path(in: CGRect(x: 0, y: 0, width: 118, height: 118)).boundingRect
                XCTAssertFalse(ink.isEmpty, "\(s) draws nothing")
                XCTAssertLessThanOrEqual(ink.width, 124, "\(s) is too wide")
                XCTAssertLessThanOrEqual(ink.height, 113, "\(s) is too high")
                XCTAssertGreaterThanOrEqual(max(ink.width, ink.height), 95, "\(s) is too small")
                XCTAssertEqual(ink.midX, 59, accuracy: 2, "\(s) is not in the middle")
                XCTAssertEqual(ink.midY, 59, accuracy: 6, "\(s) is not in the middle")
            }
        }
    }

    func testAnOwnShapeGrowsWithTheTextAndItsWeight() {
        let box = CGRect(x: 0, y: 0, width: 50, height: 50)
        func ink(_ s: Symbols, _ size: CGFloat, _ w: Font.Weight = .medium, bold: Bool = false) -> CGRect {
            Glyph(s, size: size, weight: w, bold: bold).path(in: box).boundingRect
        }
        for s in own {
            XCTAssertEqual(ink(s, 34).width, 2 * ink(s, 17).width, accuracy: 0.1, "\(s)")
            XCTAssertGreaterThan(ink(s, 17, bold: true).width, ink(s, 17).width, "\(s)")
            XCTAssertGreaterThan(ink(s, 17, .semibold).width, ink(s, 17).width, "\(s)")
        }
    }

    /// The states of the YubiKey and the two servers are different pictures.
    func testNoTwoOwnShapesAreTheSame() {
        let box = CGRect(x: 0, y: 0, width: 100, height: 100)
        for (i, a) in own.enumerated() {
            for b in own.dropFirst(i + 1) { XCTAssertNotEqual(Glyph(a, size: 80).path(in: box), Glyph(b, size: 80).path(in: box), "\(a), \(b)") }
        }
    }

    /// A line through the middle fills whole pixels on a screen with 1 pixel a point.
    func testTheMiddleIsSharpAtOnePixelAPoint() {
        for side in [15.0, 16, 17] {
            let ink = Glyph(.commit, size: 13, sharp: true).path(in: CGRect(x: 0, y: 0, width: side, height: side)).boundingRect
            XCTAssertEqual(ink.midY - ink.midY.rounded(.down), 0.5, accuracy: 0.01)
        }
    }

    /// In a place with a slot every icon has the same width, so the text after it starts on one line.
    @MainActor func testEveryIconFillsItsSlot() throws {
        for place in [Icon.Place.row, .cardHeader, .cardRow, .notice, .sidebar, .menu] {
            for s in Symbols.allCases {
                let r = ImageRenderer(content: Icon(s, place))
                r.scale = 2
                let picture = try XCTUnwrap(r.cgImage, "\(s)")
                XCTAssertEqual(CGFloat(picture.width) / 2, Theme.Size.leadColumn, "\(s) in \(place)")
            }
        }
    }
    #endif

    #if os(macOS)
    func testEveryPictureForAppKitTakesTheColorOfItsPlace() throws {
        for s in Symbols.allCases { XCTAssertTrue(try XCTUnwrap(s.picture(size: 18), "\(s)").isTemplate, "\(s)") }
    }

    /// Only `Icon` draws an SF Symbol, so all of them keep one size and one weight.
    func testNoScreenDrawsASymbolByItself() throws {
        let app = (0..<4).reduce(URL(fileURLWithPath: #filePath)) { u, _ in u.deletingLastPathComponent() }
        var seen = 0
        for folder in ["AgentSignCore/Sources", "App", "Content", "Service"] {
            let files = try XCTUnwrap(FileManager.default.enumerator(at: app.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let f as URL in files where f.pathExtension == "swift" && f.lastPathComponent != "Icon.swift" {
                seen += 1
                let text = try String(contentsOf: f, encoding: .utf8)
                for way in ["systemName:", "systemImage:", "systemSymbolName:"] {
                    XCTAssertFalse(text.contains(way), "\(f.lastPathComponent) uses \(way) Use Icon.")
                }
            }
        }
        XCTAssertGreaterThan(seen, 50)
    }
    #endif

    #if canImport(SwiftUI)
    func testADrawnNameDoesNotBreakAtItsHyphen() {
        XCTAssertEqual(Theme.drawnName("build-vm-2"), "build\u{2011}vm\u{2011}2")
        XCTAssertEqual(Theme.drawnName("web_01"), "web_01")
        XCTAssertEqual(Theme.drawnName("build-vm", breaks: true), "build\u{2011}\u{200B}vm")
        XCTAssertEqual(Theme.drawnName("for 8 h, 15 min or 48 s left, 8 hosts"), "for 8\u{A0}h, 15\u{A0}min or 48\u{A0}s left, 8 hosts")
        // A long name breaks after a hyphen, and not inside its number. Short names beside it stay whole.
        XCTAssertEqual(Theme.drawnName("a-b night-shift-of-0001"), "a\u{2011}b night\u{2011}\u{200B}shift\u{2011}\u{200B}of\u{2011}\u{200B}0001")
    }
    #endif
}
