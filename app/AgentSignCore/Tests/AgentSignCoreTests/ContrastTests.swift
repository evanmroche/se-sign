import Foundation
import XCTest
@testable import AgentSignCore
#if os(macOS)
import AppKit
import SwiftUI
#endif

/// Every color that a screen may draw on another one, with the formula of WCAG 2.2: 4.5:1 for words,
/// and 3:1 for marks, borders, and switches.
final class ContrastTests: XCTestCase {
    struct RGBValue {
        var r, g, b: Double

        init(_ c: RGB) { (r, g, b) = (c.r, c.g, c.b) }

        /// `tint` drawn over `under`.
        init(_ tint: RGB, _ opacity: Double, over under: RGBValue) {
            r = tint.r * opacity + under.r * (1 - opacity)
            g = tint.g * opacity + under.g * (1 - opacity)
            b = tint.b * opacity + under.b * (1 - opacity)
        }

        var luminance: Double {
            func linear(_ x: Double) -> Double { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }
    }

    struct Look {
        let name: String, dark: Bool, more: Bool
        func of(_ t: ColorToken) -> RGBValue { RGBValue(t.rgb(dark: dark, increasedContrast: more)) }
        func of(_ t: TintToken, over page: RGBValue) -> RGBValue {
            RGBValue(t.color.rgb(dark: dark, increasedContrast: more),
                     t.opacity.value(dark: dark, increasedContrast: more), over: page)
        }
        /// The pages and rows that iOS draws, and the surfaces of the card.
        var surfaces: [RGBValue] {
            (dark ? [0x000000, 0x1C1C1E, 0x2C2C2E] : [0xF2F2F7, 0xFFFFFF]).map { RGBValue(RGB($0)) }
                + [of(ThemeTokens.cardPage), of(ThemeTokens.cardSurface)]
        }
    }

    static let looks = [Look(name: "light", dark: false, more: false), Look(name: "dark", dark: true, more: false),
                        Look(name: "light, more contrast", dark: false, more: true),
                        Look(name: "dark, more contrast", dark: true, more: true)]

    static let words: [(String, ColorToken)] = [
        ("textPrimary", ThemeTokens.textPrimary), ("textSecondary", ThemeTokens.textSecondary),
        ("textLink", ThemeTokens.textLink), ("textOK", ThemeTokens.textOK),
        ("textWarning", ThemeTokens.textWarning), ("textDanger", ThemeTokens.textDanger),
    ]
    static let marks: [(String, ColorToken)] = [
        ("dotOK", ThemeTokens.dotOK), ("dotIdle", ThemeTokens.dotIdle), ("dotWarning", ThemeTokens.dotWarning),
        ("dotDanger", ThemeTokens.dotDanger), ("controlBorder", ThemeTokens.controlBorder),
        ("claimRule", ThemeTokens.claimRule),
    ]

    func contrast(_ a: RGBValue, _ b: RGBValue) -> Double {
        let (x, y) = (a.luminance, b.luminance)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    func check(_ name: String, _ top: RGBValue, _ under: RGBValue, _ limit: Double, _ look: Look,
               file: StaticString = #filePath, line: UInt = #line) {
        let c = contrast(top, under)
        XCTAssertGreaterThanOrEqual(c, limit, "\(name), \(look.name): \(c)", file: file, line: line)
    }

    func testTheFormula() {
        func c(_ a: UInt32, _ b: UInt32) -> Double { contrast(RGBValue(RGB(a)), RGBValue(RGB(b))) }
        XCTAssertEqual(c(0x000000, 0xFFFFFF), 21, accuracy: 0.001)
        XCTAssertEqual(c(0xFFFFFF, 0x4A6BD9), 4.78, accuracy: 0.01)
        XCTAssertEqual(c(0x777777, 0xFFFFFF), 4.48, accuracy: 0.01)
    }

    func testWordsAndMarksOnEverySurface() {
        for look in Self.looks {
            for (i, page) in look.surfaces.enumerated() {
                for (name, t) in Self.words { check("\(name) on surface \(i)", look.of(t), page, 4.5, look) }
                for (name, t) in Self.marks { check("\(name) on surface \(i)", look.of(t), page, 3, look) }
            }
        }
    }

    /// The bare window of the Mac: white or nearly black since macOS 26, and gray before. On the
    /// light gray, green words have only 4.3:1, so they belong on a list row.
    func testWordsAndMarksOnTheBareWindowOfTheMac() {
        for look in Self.looks {
            for hex: UInt32 in look.dark ? [0x1E1E1E, 0x323232] : [0xFFFFFF, 0xECECEC] {
                let window = RGBValue(RGB(hex))
                for (name, t) in Self.words where name != "textOK" || hex != 0xECECEC {
                    check("\(name) on the window", look.of(t), window, 4.5, look)
                }
                for (name, t) in Self.marks { check("\(name) on the window", look.of(t), window, 3, look) }
            }
        }
    }

    func testWordsAndControlsOnTheTintedBlocks() {
        typealias T = ThemeTokens
        let blocks: [(String, TintToken, words: [ColorToken], marks: [ColorToken])] = [
            ("warning", T.tintWarning, [T.textPrimary, T.textSecondary, T.textWarning],
             [T.dotWarning, T.switchOff, T.switchOn, T.controlBorder]),
            ("danger", T.tintDanger, [T.textPrimary, T.textSecondary, T.textDanger, T.textWarning],
             [T.dotDanger, T.switchOff, T.switchOn, T.controlBorder]),
            ("accent", T.tintAccent, [T.textPrimary, T.textLink], []),
        ]
        for look in Self.looks {
            for (name, tint, words, marks) in blocks {
                let block = look.of(tint, over: look.of(T.cardPage))
                for (i, t) in words.enumerated() { check("word \(i) on \(name)", look.of(t), block, 4.5, look) }
                for (i, t) in marks.enumerated() { check("mark \(i) on \(name)", look.of(t), block, 3, look) }
            }
            // A block can also stand on the raised surface.
            for (name, tint, word) in [("warning", T.tintWarning, T.textPrimary), ("danger", T.tintDanger, T.textPrimary),
                                       ("accent", T.tintAccent, T.textLink)] {
                check("word on \(name), raised", look.of(word), look.of(tint, over: look.of(T.cardSurface)), 4.5, look)
            }
        }
    }

    func testButtonsSwitchAndDemoBand() {
        typealias T = ThemeTokens
        for look in Self.looks {
            check("accent button", look.of(T.onAccent), look.of(T.accentFill), 4.5, look)
            check("neutral button", look.of(T.textPrimary), look.of(T.neutralFill), 4.5, look)
            check("strong button", look.of(T.onStrong), look.of(T.strongFill), 4.5, look)
            check("switch off", look.of(T.switchKnob), look.of(T.switchOff), 3, look)
            check("switch on", look.of(T.switchKnob), look.of(T.switchOn), 3, look)
            check("demo stripe", look.of(T.demoText), look.of(T.demoStripe), 4.5, look)
            check("demo plate", look.of(T.demoText), look.of(T.demoPlate), 4.5, look)
        }
    }

    #if os(macOS)
    func resolve(_ color: Color, _ look: Look) throws -> (RGBValue, alpha: Double) {
        var out: NSColor?
        Theme.moreContrast = look.more
        defer { Theme.moreContrast = false }
        try XCTUnwrap(NSAppearance(named: look.dark ? .darkAqua : .aqua)).performAsCurrentDrawingAppearance {
            out = NSColor(color).usingColorSpace(.sRGB)
        }
        let c = try XCTUnwrap(out)
        var v = RGBValue(RGB(0))
        (v.r, v.g, v.b) = (c.redComponent, c.greenComponent, c.blueComponent)
        return (v, c.alphaComponent)
    }

    /// The drawn color is the value of the look, not only a value in a table.
    func testEachLookDrawsItsOwnColor() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast, "Increase Contrast is on")
        for look in Self.looks {
            for (color, token) in [(Theme.Ink.link, ThemeTokens.textLink), (Theme.Dot.ok, ThemeTokens.dotOK),
                                   (Theme.Fill.strong, ThemeTokens.strongFill)] {
                let (drawn, alpha) = try resolve(color, look)
                let want = look.of(token)
                XCTAssertEqual(drawn.r, want.r, accuracy: 0.002, look.name)
                XCTAssertEqual(drawn.g, want.g, accuracy: 0.002, look.name)
                XCTAssertEqual(drawn.b, want.b, accuracy: 0.002, look.name)
                XCTAssertEqual(alpha, 1)
            }
            XCTAssertEqual(try resolve(Theme.hairline, look).alpha, look.more ? 0.30 : (look.dark ? 0.11 : 0.10),
                           accuracy: 0.002, look.name)
        }
    }

    /// The rows of the Mac's own lists, on the system that runs the test.
    func testWordsAndMarksOnTheListsOfTheMac() throws {
        for look in Self.looks {
            let row = try resolve(Theme.surface, look).0
            for (name, t) in Self.words { check("\(name) on a list", look.of(t), row, 4.5, look) }
            for (name, t) in Self.marks { check("\(name) on a list", look.of(t), row, 3, look) }
        }
    }
    #endif
}
