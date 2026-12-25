/// The raw values of the look: colors as plain numbers, and the names of the symbols. There is no
/// SwiftUI here, so the contrast test and other pure code can use them on every platform.
/// Screens use `Theme`, never these numbers.

/// One sRGB color, as 0xRRGGBB.
public struct RGB: Equatable, Sendable {
    public let hex: UInt32
    public init(_ hex: UInt32) { self.hex = hex }
    public var r: Double { Double((hex >> 16) & 0xFF) / 255 }
    public var g: Double { Double((hex >> 8) & 0xFF) / 255 }
    public var b: Double { Double(hex & 0xFF) / 255 }
}

/// One color in four looks. "IC" is the system setting Increase Contrast.
public struct ColorToken: Equatable, Sendable {
    public let light, dark, lightIC, darkIC: RGB
    public init(_ light: UInt32, _ dark: UInt32, _ lightIC: UInt32, _ darkIC: UInt32) {
        self.light = RGB(light)
        self.dark = RGB(dark)
        self.lightIC = RGB(lightIC)
        self.darkIC = RGB(darkIC)
    }

    /// The same color in every look.
    public init(_ hex: UInt32) { self.init(hex, hex, hex, hex) }

    public func rgb(dark isDark: Bool, increasedContrast: Bool) -> RGB {
        if isDark { return increasedContrast ? darkIC : dark }
        return increasedContrast ? lightIC : light
    }
}

/// How strong a see-through color is in each look.
public struct OpacityToken: Equatable, Sendable {
    public let light, dark, lightIC, darkIC: Double
    public init(light: Double, dark: Double, increasedContrast: Double? = nil) {
        self.light = light
        self.dark = dark
        self.lightIC = increasedContrast ?? light
        self.darkIC = increasedContrast ?? dark
    }

    public func value(dark isDark: Bool, increasedContrast: Bool) -> Double {
        if isDark { return increasedContrast ? darkIC : dark }
        return increasedContrast ? lightIC : light
    }
}

/// A color that is drawn over a surface, such as the block of a notice.
public struct TintToken: Equatable, Sendable {
    public let color: ColorToken
    public let opacity: OpacityToken
}

/// ContrastTests checks every pair that a screen may draw. Change a value only together with it.
public enum ThemeTokens {
    // Surfaces of the approval card, on the iPhone and the Mac.
    public static let cardPage = ColorToken(0xF2F2F7, 0x1C1C1E, 0xF2F2F7, 0x1C1C1E)
    public static let cardSurface = ColorToken(0xFFFFFF, 0x2C2C2E, 0xFFFFFF, 0x2C2C2E)

    // Text and small symbols: 4.5:1 or more on every surface.
    public static let textPrimary = ColorToken(0x1C1C1E, 0xF5F5F7, 0x000000, 0xFFFFFF)
    public static let textSecondary = ColorToken(0x5F6068, 0xA9AAB2, 0x44454C, 0xD0D1D8)
    public static let textLink = ColorToken(0x3355C4, 0x9DB1F7, 0x2440A0, 0xB9C7FA)
    public static let textOK = ColorToken(0x1A7F37, 0x3DD36B, 0x11622A, 0x7BE89B)
    public static let textWarning = ColorToken(0x8A5700, 0xF5B13D, 0x6B4300, 0xFFCB74)
    public static let textDanger = ColorToken(0xBC2525, 0xFF8080, 0x9C1717, 0xFFABAB)

    // Dots, large symbols, control borders: 3:1 or more on every surface.
    public static let dotOK = ColorToken(0x1C9A45, 0x30C463, 0x11622A, 0x7BE89B)
    public static let dotIdle = ColorToken(0x7F828B, 0x8E9099, 0x5F6068, 0xC4C5CC)
    public static let dotWarning = ColorToken(0xB87100, 0xF0A52A, 0x8A5700, 0xFFCB74)
    public static let dotDanger = ColorToken(0xD93636, 0xF56A6A, 0xA81C1C, 0xFFABAB)
    public static let controlBorder = ColorToken(0x7C7D86, 0x8A8B94, 0x5F6068, 0xC4C5CC)
    /// The rule beside what a relay claims. 3:1 or more, because it carries a meaning.
    public static let claimRule = ColorToken(0x85868F, 0x81828B, 0x5F6068, 0xC4C5CC)

    // Button fills. onAccent goes on accentFill, textPrimary on neutralFill, onStrong on strongFill.
    public static let accentFill = ColorToken(0x4A6BD9, 0x4A6BD9, 0x2F4FB8, 0x3457C4)
    public static let onAccent = ColorToken(0xFFFFFF)
    public static let neutralFill = ColorToken(0xDFDFE5, 0x48484B, 0xDFDFE5, 0x48484B)
    /// Deny on a high-risk card.
    public static let strongFill = ColorToken(0x3A3A3F, 0xE5E5EA, 0x000000, 0xFFFFFF)
    public static let onStrong = ColorToken(0xFFFFFF, 0x1C1C1E, 0xFFFFFF, 0x000000)

    // The switch on a notice. 3:1 or more on both tinted blocks, on and off.
    public static let switchOff = ColorToken(0x6E6F78, 0x8E8F98, 0x4F5058, 0xC4C5CC)
    public static let switchOn = ColorToken(0x3F60CF, 0x7089EC, 0x2F4FB8, 0xB9C7FA)
    public static let switchKnob = ColorToken(0xFFFFFF, 0xFFFFFF, 0xFFFFFF, 0x1C1C1E)

    // The band on every demo screen and card. With Increase Contrast it is plain, without stripes.
    public static let demoStripe = ColorToken(0xC9CAD1, 0xA9AAB2, 0xDFDFE5, 0xDFDFE5)
    public static let demoPlate = ColorToken(0xFFFFFF, 0xE5E5EA, 0xDFDFE5, 0xDFDFE5)
    public static let demoText = ColorToken(0x1C1C1E)

    // The orange of the app tile. It is a picture: no text and no meaning rests on it.
    public static let tileTop = ColorToken(0xFFA030)
    public static let tileBottom = ColorToken(0xF07800)
    public static let tileMark = ColorToken(0xFFFFFF)

    // The tinted blocks.
    public static let tintWarning = TintToken(color: dotWarning, opacity: .init(light: 0.10, dark: 0.13))
    public static let tintDanger = TintToken(color: dotDanger, opacity: .init(light: 0.09, dark: 0.14))
    public static let tintAccent = TintToken(color: ColorToken(0x4A6BD9, 0x9DB1F7, 0x2440A0, 0xB9C7FA),
                                             opacity: .init(light: 0.10, dark: 0.16))

    public static let hairline = TintToken(color: textPrimary,
                                           opacity: .init(light: 0.10, dark: 0.11, increasedContrast: 0.30))
    /// The inner edge of the desk card in the dark look, so that it stands out on a dark terminal.
    public static let cardEdge = TintToken(color: ColorToken(0xF5F5F7), opacity: .init(light: 0, dark: 0.16))
}

/// Every SF Symbol of the app, by meaning. One symbol has one meaning: the compiler refuses the
/// same name twice. A wrong name draws nothing and gives no error, so SymbolTests loads each one.
public enum Symbols: String, CaseIterable, Sendable {
    // What a request asks for.
    case login = "terminal"
    /// A commit, and the key that signs it.
    case commit = "signature"
    case tag
    /// SSH access, and its key.
    case access = "key.radiowaves.forward"

    // Things.
    case relay = "server.rack"
    case trustedHost = "pin"
    case key
    case yubiKey = "key.horizontal.fill"
    case yubiKeyOut = "cable.connector.slash"
    case touchKey = "hand.tap.fill"
    case faceID = "faceid"
    case touchID = "touchid"
    case mac = "laptopcomputer"
    case iPhone = "iphone"
    /// A program on another machine.
    case program = "macwindow"
    case password = "ellipsis.rectangle"
    case camera
    case pushService = "cloud"

    // What a commit does to a file.
    case addedFile = "plus.square"
    case changedFile = "pencil"
    case deletedFile = "minus.square"
    case executable = "play.square"
    case link
    case submodule = "shippingbox"

    // Pages and lists.
    case history = "clock.arrow.circlepath"
    case requests = "list.bullet"
    /// The first page of the desk window.
    case overview = "square.grid.2x2"
    case notifications = "bell"
    case timeSensitive = "bell.badge"
    case update = "arrow.down.to.line"
    case settings = "gearshape"

    // Results and states. StatusMark draws the last five.
    case approved = "checkmark.circle.fill"
    case denied = "minus.circle"
    case expired = "hourglass"
    /// The time left, when it is short.
    case timeLeft = "clock"
    case unknown = "questionmark.circle"
    case notice = "exclamationmark.triangle.fill"
    case danger = "exclamationmark.octagon.fill"
    case working = "circle.fill"
    case off = "circle"
    case checking = "circle.dotted"

    // Controls.
    case copy = "doc.on.doc"
    /// Takes the place of `copy` for a moment.
    case copied = "checkmark"
    case share = "square.and.arrow.up"
    case add = "plus"
    case opensPage = "chevron.right"
    case unfold = "chevron.down"
    case opensSafari = "arrow.up.right"
}
