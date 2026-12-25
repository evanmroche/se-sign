#if canImport(SwiftUI)
import SwiftUI

/// The shared look of every Agent Sign screen: quiet and neutral, in the style of Tailscale's apps.
/// Neutral surfaces, small gray section labels, grouped rounded lists with hairline dividers,
/// a mark for status, and monospaced values. Orange stays for the app tile only.
/// A screen takes each color, size, and font from here, so the iPhone and the Mac stay one family.
public enum Theme {
    // MARK: Colors

    /// For words, and for symbols up to 17 pt.
    public enum Ink {
        public static let primary = color(ThemeTokens.textPrimary)
        public static let secondary = color(ThemeTokens.textSecondary)
        public static let link = color(ThemeTokens.textLink)
        public static let ok = color(ThemeTokens.textOK)
        public static let warning = color(ThemeTokens.textWarning)
        public static let danger = color(ThemeTokens.textDanger)
    }

    /// For status shapes and large symbols. Too light for words.
    public enum Dot {
        public static let ok = color(ThemeTokens.dotOK)
        public static let idle = color(ThemeTokens.dotIdle)
        public static let warning = color(ThemeTokens.dotWarning)
        public static let danger = color(ThemeTokens.dotDanger)
    }

    /// Button fills, and the text on them. Ink.primary goes on `neutral`.
    public enum Fill {
        public static let accent = color(ThemeTokens.accentFill)
        public static let onAccent = color(ThemeTokens.onAccent)
        public static let neutral = color(ThemeTokens.neutralFill)
        public static let strong = color(ThemeTokens.strongFill)
        public static let onStrong = color(ThemeTokens.onStrong)
    }

    /// The blocks behind a notice, a danger, and a selected choice. Draw them over the card's page
    /// or surface.
    public enum Tint {
        public static let warning = color(ThemeTokens.tintWarning)
        public static let danger = color(ThemeTokens.tintDanger)
        public static let accent = color(ThemeTokens.tintAccent)
    }

    /// The switch on a notice.
    public enum Switch {
        public static let off = color(ThemeTokens.switchOff)
        public static let on = color(ThemeTokens.switchOn)
        public static let knob = color(ThemeTokens.switchKnob)
    }

    /// The band on every demo screen and card. Nothing else may use these.
    public enum Demo {
        public static let stripe = color(ThemeTokens.demoStripe)
        public static let plate = color(ThemeTokens.demoPlate)
        public static let text = color(ThemeTokens.demoText)
    }

    /// The approval card draws its own page and raised surface, so it looks the same on each OS.
    public static let cardPage = color(ThemeTokens.cardPage)
    public static let cardSurface = color(ThemeTokens.cardSurface)
    public static let cardEdge = color(ThemeTokens.cardEdge)
    public static let controlBorder = color(ThemeTokens.controlBorder)
    /// The rule beside what a relay claims. Nothing else may use it.
    public static let claimRule = color(ThemeTokens.claimRule)
    public static let hairline = color(ThemeTokens.hairline)

    /// The page and the rows of system lists.
    public static var background: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemGroupedBackground)
        #endif
    }

    public static var surface: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemGroupedBackground)
        #endif
    }

    /// A quiet surface inside a row of a system list.
    public static var surfaceInRow: Color {
        #if os(macOS)
        Fill.neutral
        #else
        Color(uiColor: .tertiarySystemGroupedBackground)
        #endif
    }

    public static func color(_ t: ColorToken) -> Color {
        color(TintToken(color: t, opacity: .init(light: 1, dark: 1)))
    }

    /// A color that follows the light and dark look and the setting Increase Contrast.
    public static func color(_ t: TintToken) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { look in
            let match = look.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua,
                                              .accessibilityHighContrastDarkAqua])
            let dark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
            let more = moreContrast || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            let c = t.color.rgb(dark: dark, increasedContrast: more)
            return NSColor(srgbRed: c.r, green: c.g, blue: c.b,
                           alpha: t.opacity.value(dark: dark, increasedContrast: more))
        })
        #else
        Color(uiColor: UIColor { traits in
            let dark = traits.userInterfaceStyle == .dark
            let more = moreContrast || traits.accessibilityContrast == .high
            let c = t.color.rgb(dark: dark, increasedContrast: more)
            return UIColor(red: c.r, green: c.g, blue: c.b,
                           alpha: t.opacity.value(dark: dark, increasedContrast: more))
        })
        #endif
    }

    #if DEBUG
    /// Draws the look of Increase Contrast without the setting, for tests and pictures: the Mac gives
    /// no window that look on its own. Set it before the view is made.
    public static var moreContrast = false
    #else
    static let moreContrast = false
    #endif

    // MARK: Sizes

    /// The gaps between elements. Use no other number.
    public enum Space {
        public static let xs: CGFloat = 4, s: CGFloat = 8, m: CGFloat = 12, l: CGFloat = 16, xl: CGFloat = 22
    }

    public enum Radius {
        #if os(macOS)
        public static let card: CGFloat = 18, block: CGFloat = 10, control: CGFloat = 8
        #else
        public static let card: CGFloat = 22, block: CGFloat = 12, control: CGFloat = 12
        #endif
    }

    public enum Size {
        /// The column for a mark or a symbol before the text of a row, and the gap after it.
        public static let leadColumn: CGFloat = 20
        /// The column for the labels of facts on the card, and the gap after it.
        public static let labelColumn: CGFloat = 78, labelGap: CGFloat = 10
        public static let claimRule: CGFloat = 3, claimGap: CGFloat = 12
        public static let headerToAct: CGFloat = 10
        public static let blockGap: CGFloat = 14
        public static let groupHeaderGap: CGFloat = 6
        public static let buttonGap: CGFloat = 10
        public static let timeButtonGap: CGFloat = 8
        /// Room in a button for the sign of a key, on the Mac.
        public static let keyRoom: CGFloat = 24
        /// The least height of the part of the card that scrolls. With less room, everything
        /// between the header and the footer scrolls.
        public static let cardMiddle: CGFloat = 88
        public static let resultSymbol: CGFloat = 26, sheetSymbol: CGFloat = 22, approvedMark: CGFloat = 30
        /// Under a result, before its link.
        public static let linkGap: CGFloat = 7
        /// From the hairline of the footer to the first baseline of a result.
        public static let resultBaseline: CGFloat = 28
        #if os(macOS)
        public static let leadGap: CGFloat = 9
        public static let cardPadding: CGFloat = 20
        public static let cardWidth: CGFloat = 460, smallPanelWidth: CGFloat = 360, trustSheetWidth: CGFloat = 440
        public static let button: CGFloat = 36, timeButton: CGFloat = 32
        public static let hitArea: CGFloat = 28
        public static let footerMin: CGFloat = 74
        public static let switchTrack = CGSize(width: 38, height: 22)
        #else
        public static let leadGap: CGFloat = 11
        public static let cardPadding: CGFloat = 16
        public static let button: CGFloat = 50, timeButton: CGFloat = 44
        /// Deny on the iPhone. Approve takes the rest.
        public static let denyWidth: CGFloat = 104
        public static let hitArea: CGFloat = 44
        public static let footerMin: CGFloat = 92
        public static let switchTrack = CGSize(width: 50, height: 30)
        #endif
    }

    #if os(macOS)
    public static let rowPadding = EdgeInsets(top: 7, leading: 12, bottom: 7, trailing: 12)
    #else
    public static let rowPadding = EdgeInsets(top: 9, leading: 12, bottom: 9, trailing: 12)
    #endif

    /// How strong a button draws while it cannot be used, and while it is pressed.
    public enum Opacity {
        public static let notReady = 0.42, pressed = 0.7
    }

    /// Where text stops growing, for the parts that must stay on the screen. All other text grows
    /// to the end. Use it with `dynamicTypeSize(_:)`.
    public enum TextLimit {
        /// The header, the time left, and the pinned line of a notice.
        public static let header = ...DynamicTypeSize.accessibility1
        public static let button = ...DynamicTypeSize.accessibility2
    }

    // MARK: Names

    private static let longName = 16

    /// The name of a relay, host, or device as it is drawn: a name of 16 characters or less never breaks
    /// at a hyphen (U+2011 takes its place). For drawing only. Give VoiceOver, the clipboard, a search, and every
    /// comparison the real name, and never use it for a command or a monospaced value.
    public static func drawnName(_ name: String) -> String {
        // A long name must break somewhere, and after a hyphen is better than inside a number.
        name.split(separator: " ", omittingEmptySubsequences: false).map { word in
            word.replacingOccurrences(of: "-", with: word.count > longName ? "\u{2011}\u{200B}" : "\u{2011}")
        }.joined(separator: " ")
    }

    // MARK: Settings

    /// The UserDefaults key of the "Show details" toggle. On iOS it is in the App Group, so the
    /// app and the notification card share it. One value for every screen of a device.
    public static let showDetailsKey = "showDetails"
    /// The UserDefaults key of the desk's menu bar icon toggle.
    public static let showMenuBarIconKey = "showMenuBarIcon"

    // MARK: Older names, for the screens that still use them

    public static let online = Dot.ok
    public static let idle = Dot.idle
    /// These two also color words, so they take the darker ink.
    public static let warning = Ink.warning
    public static let danger = Ink.danger
    public static let accent = Fill.accent
    public static let cornerRadius = Radius.block
}

// MARK: - Type

/// What a text is for. The role gives its font and its color, so no screen writes a font size.
/// The iPhone uses the text styles of the system, which grow with the owner's text size. The Mac has
/// no such setting, so it uses fixed sizes.
public enum TextRole: CaseIterable, Sendable {
    /// Agent Sign's own sentence for what happens: the title of the card.
    case act
    /// The subject or the tag name under the act, in curly quotes.
    case subject
    case pageTitle
    /// The state at the top of home and of the desk overview.
    case status
    case row
    case button
    /// A value on the card, the text of a notice, the time left.
    case value
    /// The bold fact of a notice. Set the color: warning or danger.
    case noticeTitle
    case resultTitle
    case resultText
    /// `resultText` in a sheet. It is smaller on the Mac.
    case resultTextInSheet
    /// The second line of a row, and a label on the card.
    case note
    case groupHeader
    /// The kind of the request in the header of the card.
    case kind

    /// For a fingerprint, a hash, a relay ID, a key name, or a command, set `mono`.
    public func font(mono: Bool = false) -> Font {
        #if os(macOS)
        if mono { return .system(size: 12, design: .monospaced) }
        return .system(size: macSize, weight: weight)
        #else
        if mono { return .system(style, design: .monospaced) }
        return .system(style, weight: weight)
        #endif
    }

    public var color: Color {
        switch self {
        case .resultText, .resultTextInSheet, .note, .groupHeader: return Theme.Ink.secondary
        default: return Theme.Ink.primary
        }
    }

    private var weight: Font.Weight {
        switch self {
        case .pageTitle: return .bold
        case .act, .status, .button, .noticeTitle, .resultTitle, .kind: return .semibold
        case .groupHeader: return .medium
        case .subject, .row, .value, .resultText, .resultTextInSheet, .note: return .regular
        }
    }

    #if os(macOS)
    private var macSize: CGFloat {
        switch self {
        case .act: return 20
        case .subject, .pageTitle: return 17
        case .status: return 16
        case .button, .resultTitle: return 14
        case .row, .value, .noticeTitle, .resultText: return 13
        case .resultTextInSheet, .note, .groupHeader, .kind: return 12
        }
    }
    #else
    private var style: Font.TextStyle {
        switch self {
        case .act: return .title2
        case .subject, .status: return .title3
        case .pageTitle: return .largeTitle
        case .row: return .body
        case .button, .resultTitle: return .headline
        case .value, .noticeTitle, .resultText, .resultTextInSheet: return .subheadline
        case .note, .groupHeader, .kind: return .footnote
        }
    }
    #endif
}

extension View {
    /// The font and the color of a role. `color` replaces the color of the role.
    public func textRole(_ role: TextRole, mono: Bool = false, color: Color? = nil) -> some View {
        font(role.font(mono: mono)).foregroundStyle(color ?? role.color)
    }
}

// MARK: - Symbols

extension Image {
    public init(_ symbol: Symbols) { self.init(systemName: symbol.rawValue) }
}

extension Label where Title == Text, Icon == Image {
    /// The title is shown as it is, with no Markdown and no translation.
    public init(_ title: String, symbol: Symbols) {
        self.init { Text(verbatim: title) } icon: { Image(symbol) }
    }
}

// MARK: - Environment

private struct LessMotionKey: EnvironmentKey {
    static let defaultValue: Bool? = nil
}

private struct NowKey: EnvironmentKey {
    static let defaultValue: @Sendable () -> Date = { Date() }
}

extension EnvironmentValues {
    /// The setting Increase Contrast, for borders that show only then. A test sets
    /// `Theme.moreContrast`, which changes the colors too.
    public var increasedContrast: Bool { Theme.moreContrast || colorSchemeContrast == .increased }

    /// The setting Reduce Motion. A test can set it.
    public var lessMotion: Bool {
        get { self[LessMotionKey.self] ?? accessibilityReduceMotion }
        set { self[LessMotionKey.self] = newValue }
    }

    /// The clock. A view never reads the real one, so that a test can stop the time.
    public var now: @Sendable () -> Date {
        get { self[NowKey.self] }
        set { self[NowKey.self] = newValue }
    }
}

// MARK: - Shared parts

/// A button that draws its own label and only gets lighter while it is pressed.
public struct PressStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? Theme.Opacity.pressed : 1)
    }
}

/// A line of one pixel between rows. `inset` keeps it away from both sides.
public struct Hairline: View {
    @Environment(\.displayScale) private var displayScale
    private let inset: CGFloat
    public init(inset: CGFloat = 0) { self.inset = inset }
    public var body: some View {
        Theme.hairline
            .frame(height: 1 / max(displayScale, 1))
            .padding(.horizontal, inset)
            .accessibilityHidden(true)
    }
}

/// A small round status dot. New screens use `StatusMark`.
public struct StatusDot: View {
    let color: Color
    let size: CGFloat
    public init(_ color: Color, size: CGFloat = 8) {
        self.color = color
        self.size = size
    }
    public var body: some View {
        Circle().fill(color).frame(width: size, height: size)
    }
}

/// A small gray section label above a grouped list.
public struct SectionLabel: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }
}

/// A grouped, rounded list: rows on one surface, separated by hairlines.
public struct GroupedList<Content: View>: View {
    let content: Content
    public init(@ViewBuilder content: () -> Content) { self.content = content() }
    public var body: some View {
        VStack(spacing: 0) { content }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(Theme.hairline))
    }
}

/// The "Show details" / "Hide details" control. Bind it to an @AppStorage(Theme.showDetailsKey).
public struct DetailsToggle: View {
    @Binding var on: Bool
    public init(on: Binding<Bool>) { _on = on }
    public var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { on.toggle() }
        } label: {
            HStack(spacing: 4) {
                Text(on ? "Hide details" : "Show details")
                Image(systemName: "chevron.down").rotationEffect(.degrees(on ? 180 : 0))
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(Theme.Ink.link)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(on ? "Hide details" : "Show details")
    }
}
#endif
