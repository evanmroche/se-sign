/// Every icon of both apps, by meaning. One icon has one meaning: the compiler refuses the same name
/// twice. Outlines say what a thing is. Only a result, a warning and a status are filled.
/// The name is an SF Symbol, or starts with "own." for a shape that `Glyph` draws. A wrong name
/// draws nothing and gives no error, so SymbolTests loads each one.
public enum Symbols: String, CaseIterable, Sendable {
    // What a request asks for.
    case login = "terminal"
    /// A commit, and the key that signs it.
    case commit = "own.commit"
    case tag
    /// SSH access for some time, and its key: a door that stands open.
    case access = "door.left.hand.open"
    case unknown = "questionmark.circle"

    // Who asks.
    case agent = "own.agent"
    /// A program that is no known agent.
    case program = "own.program"

    // Things.
    case relay = "own.relay"
    case trustedHost = "own.host"
    case key
    case yubiKey = "own.yubikey"
    case yubiKeyOut = "own.yubikey.out"
    case touchKey = "own.yubikey.touch"
    case faceID = "faceid"
    case touchID = "touchid"
    case password = "ellipsis.rectangle"
    case mac = "own.mac"
    case iPhone = "own.iphone"
    case camera

    // Pages and lists.
    /// The first page of the desk window.
    case overview = "square.grid.2x2"
    case history = "clock.arrow.circlepath"
    case requests = "tray"
    case notifications = "bell"
    case timeSensitive = "bell.badge"
    case update = "arrow.down.circle"
    case settings = "gearshape"

    // What a commit does to a file.
    case addedFile = "plus.square"
    case changedFile = "dot.square"
    case deletedFile = "minus.square"
    case executable = "play.square"
    case link
    case submodule = "shippingbox"

    // Results.
    case approved = "checkmark.circle.fill"
    case denied = "minus.circle.fill"
    case expired = "own.clock.fill"
    /// It ended before an answer: canceled, or left to another device.
    case ended = "slash.circle.fill"
    /// Nobody knows how it ended.
    case notKnown = "questionmark.circle.fill"

    // States. StatusMark draws them.
    case notice = "exclamationmark.triangle.fill"
    case danger = "exclamationmark.octagon.fill"
    case working = "circle.fill"
    case off = "circle"
    case checking = "circle.dotted"

    // Controls.
    /// The time left, when it is short.
    case timeLeft = "own.clock"
    case copy = "square.on.square"
    /// Takes the place of `copy` for a moment.
    case copied = "checkmark"
    case share = "square.and.arrow.up"
    case add = "plus"
    case opensPage = "chevron.right"
    case unfold = "chevron.down"
    case opensSafari = "arrow.up.right"

    public var isOwn: Bool { rawValue.hasPrefix("own.") }
}

#if canImport(SwiftUI)
import SwiftUI

/// The one view that draws an icon. The place gives the size, the weight and the width of the slot,
/// so the text after an icon starts on the same line in every row. The words beside it say the same,
/// so VoiceOver skips it.
public struct Icon: View {
    public enum Place: Equatable, Sendable {
        /// The lead column of a list row.
        case row
        /// Beside the kind of the request, at the top of a card.
        case cardHeader
        /// Before a value on a card, in the lead column.
        case cardRow
        /// The bold line of a notice, in the lead column.
        case notice
        /// The sidebar of the desk window.
        case sidebar
        case menu
        case button
        /// In the bar at the top of a page, as large as the icons of the system there. It does not grow.
        case bar
        /// Before or after a line of text, with no slot.
        case text
        /// A small control beside a value, such as Copy.
        case control
        /// A chevron.
        case accessory
        /// The middle of an empty page.
        case empty
        /// As large as a circle of this width. The caller grows it with the text.
        case fit(CGFloat)
    }

    /// The drawing of a place, before it grows with the text.
    struct Metrics: Equatable {
        var size: CGFloat
        var weight = Font.Weight.medium
        var slot: CGFloat?
        var text = Font.TextStyle.body
    }

    static func metrics(_ place: Place) -> Metrics {
        let column = Theme.Size.leadColumn
        #if os(macOS)
        switch place {
        case .row: return Metrics(size: 14, slot: column)
        case .cardHeader: return Metrics(size: 14, slot: column)
        case .cardRow: return Metrics(size: 13, slot: column)
        case .notice: return Metrics(size: 15, weight: .semibold, slot: column)
        case .sidebar: return Metrics(size: 14, slot: column)
        case .menu: return Metrics(size: 13, slot: column)
        case .button, .bar: return Metrics(size: 14)
        case .text, .control: return Metrics(size: 13)
        case .accessory: return Metrics(size: 10, weight: .semibold)
        case .empty: return Metrics(size: 34, weight: .regular)
        case .fit(let side): return Metrics(size: side)
        }
        #else
        switch place {
        case .row, .sidebar, .menu: return Metrics(size: 17, slot: column)
        case .cardHeader: return Metrics(size: 15, slot: column, text: .footnote)
        case .cardRow: return Metrics(size: 15, slot: column, text: .subheadline)
        case .notice: return Metrics(size: 17, weight: .semibold, slot: column, text: .subheadline)
        case .button: return Metrics(size: 17, text: .headline)
        case .bar: return Metrics(size: 21, weight: .regular)
        case .text, .control: return Metrics(size: 15, text: .subheadline)
        case .accessory: return Metrics(size: 13, weight: .semibold, text: .footnote)
        case .empty: return Metrics(size: 48, weight: .regular, text: .largeTitle)
        case .fit(let side): return Metrics(size: side)
        }
        #endif
    }

    @Environment(\.legibilityWeight) private var legibility
    @Environment(\.displayScale) private var displayScale
    // Both as lengths, not as one factor: the system rounds each to a pixel, as it does for StatusMark.
    @ScaledMetric private var size: CGFloat
    @ScaledMetric private var slot: CGFloat
    private let symbol: Symbols
    private let metrics: Metrics
    private let grows: Bool
    private let color: Color?

    /// `color`: nil takes the one of the text around it.
    public init(_ symbol: Symbols, _ place: Place = .text, color: Color? = nil) {
        self.symbol = symbol
        self.color = color
        metrics = Self.metrics(place)
        switch place {
        case .fit, .bar: grows = false
        default: grows = true
        }
        _size = ScaledMetric(wrappedValue: metrics.size, relativeTo: metrics.text)
        _slot = ScaledMetric(wrappedValue: metrics.slot ?? 0, relativeTo: metrics.text)
    }

    public var body: some View {
        let size = grows ? size : metrics.size
        drawing(size)
            .font(.system(size: size, weight: metrics.weight))
            .imageScale(.medium)
            .symbolRenderingMode(.monochrome)
            .modifier(Ink(color: color))
            .frame(width: metrics.slot == nil ? nil : slot)
            .accessibilityHidden(true)
    }

    @ViewBuilder private func drawing(_ size: CGFloat) -> some View {
        if symbol.isOwn {
            // A hidden circle gives the frame and the baseline of an SF Symbol.
            Image(systemName: Symbols.off.rawValue).hidden().overlay {
                Glyph(symbol, size: size, weight: metrics.weight, bold: legibility == .bold, sharp: displayScale < 2)
            }
        } else {
            Image(systemName: symbol.rawValue)
        }
    }

    private struct Ink: ViewModifier {
        let color: Color?
        func body(content: Content) -> some View {
            if let color { content.foregroundStyle(color) } else { content }
        }
    }
}

// MARK: - Our own shapes

/// The shapes that SF Symbols does not have, on the same grid: the middle is the middle of the
/// capitals, a circle is one point size wide, and the line has the width of the system's weight.
struct Glyph: Shape {
    private let symbol: Symbols
    private let size: CGFloat, line: CGFloat
    private let sharp: Bool

    /// `sharp`: puts the lines through the middle on whole pixels, for a screen with 1 pixel a point.
    init(_ symbol: Symbols, size: CGFloat, weight: Font.Weight = .medium, bold: Bool = false, sharp: Bool = false) {
        self.symbol = symbol
        self.size = size
        self.sharp = sharp
        line = Self.line(weight, bold: bold)
    }

    /// The line of an SF Symbol, in hundredths of the point size.
    static func line(_ weight: Font.Weight, bold: Bool) -> CGFloat {
        switch weight {
        case .regular: return bold ? 11 : 8.1
        case .medium: return bold ? 12.7 : 9.8
        default: return bold ? 14 : 11
        }
    }

    func path(in rect: CGRect) -> Path {
        var pen = Pen(line: line)
        pen.draw(symbol)
        var middle = CGPoint(x: rect.midX, y: rect.midY)
        if sharp { middle = CGPoint(x: middle.x.rounded(.down) + 0.5, y: middle.y.rounded(.down) + 0.5) }
        return pen.path.applying(CGAffineTransform(translationX: middle.x, y: middle.y).scaledBy(x: size / 100, y: size / 100))
    }
}

/// Draws on a grid where 100 is the point size, and 0, 0 the middle. All lines have round ends.
private struct Pen {
    let line: CGFloat
    private(set) var path = Path()

    init(line: CGFloat) { self.line = line }

    mutating func draw(_ symbol: Symbols) {
        switch symbol {
        case .commit:
            circle(0, 0, 28)
            lines((-55, 0), (-28, 0))
            lines((28, 0), (55, 0))
        case .agent:
            box(-49, -21, 49, 44, 21)
            lines((0, -21), (0, -36))
            dot(0, -43, 9)
            lines((-18, 6), (-18, 17))
            lines((18, 6), (18, 17))
        case .program:
            lines((-31, -25), (-55, 0), (-31, 25))
            lines((31, -25), (55, 0), (31, 25))
            lines((11, -41), (-11, 41))
        case .relay:
            server()
        case .trustedHost:
            server()
            let check: [Point] = [(8, 27), (24, 43), (54, 8)]
            // Nothing of the box stays outside of the check.
            cut(Self.open(check + [(80, 8), (80, 70), (24, 70)]))
            cut(stroked(Self.open(check), line * 3.2))
            stroke(Self.open(check))
        case .yubiKey:
            yubiKey()
            dot(0, 16, 12)
        case .yubiKeyOut:
            // Without the touch field, because the slash goes through it.
            yubiKey()
            slash()
        case .touchKey:
            yubiKey()
            dot(0, 16, 12)
            for side: CGFloat in [-1, 1] {
                lines((45 * side, 5), (53 * side, 0))
                lines((46 * side, 22), (55 * side, 24))
            }
        case .mac:
            box(-41, -37, 41, 22, 11)
            lines((-55, 38), (55, 38))
        case .iPhone:
            box(-28, -49, 28, 49, 15)
            lines((-8, 33), (8, 33))
        case .timeLeft:
            circle(0, 0, 45)
            stroke(Self.hands)
        case .expired:
            dot(0, 0, 45 + line / 2)
            cut(stroked(Self.hands, line))
        default: break
        }
    }

    /// Four o'clock. At three the hands look like a corner, and at ten past ten like the check of an approval.
    private static let hands = open([(0, -27), (0, 0), (17, 10)])

    // MARK: Parts that more than one shape has

    private mutating func server() {
        box(-52, -41, 52, 41, 15)
        lines((-52, 0), (52, 0))
        dot(-30, -20.5, 7)
        dot(-30, 20.5, 7)
    }

    /// A security key that stands on its end, with the plug up. On its side it looks like a camera.
    private mutating func yubiKey() {
        box(-26, -19, 26, 51, 13)
        lines((-14, -19), (-14, -49), (14, -49), (14, -19))
    }

    private mutating func slash() {
        let gap = line * 0.7
        cut(stroked(Self.open([(-47 + gap, -47 - gap), (47 + gap, 47 - gap)]), line * 1.1))
        lines((-47, -47), (47, 47))
    }

    // MARK: Tools

    private typealias Point = (x: CGFloat, y: CGFloat)

    private static func open(_ points: [Point]) -> Path {
        Path { p in p.addLines(points.map { CGPoint(x: $0.x, y: $0.y) }) }
    }

    private func stroked(_ p: Path, _ width: CGFloat) -> Path {
        p.strokedPath(StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
    }

    private mutating func stroke(_ p: Path) { path = path.union(stroked(p, line)) }
    private mutating func cut(_ p: Path) { path = path.subtracting(p) }
    private mutating func lines(_ points: Point...) { stroke(Self.open(points)) }

    private mutating func box(_ left: CGFloat, _ top: CGFloat, _ right: CGFloat, _ bottom: CGFloat, _ radius: CGFloat) {
        stroke(Path(roundedRect: CGRect(x: left, y: top, width: right - left, height: bottom - top), cornerRadius: radius, style: .continuous))
    }

    private static func disc(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) -> Path {
        Path(ellipseIn: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
    }

    private mutating func circle(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) { stroke(Self.disc(x, y, r)) }
    private mutating func dot(_ x: CGFloat, _ y: CGFloat, _ r: CGFloat) { path = path.union(Self.disc(x, y, r)) }
}

// MARK: - Other ways to an icon

extension Label where Title == Text, Icon == AgentSignCore.Icon {
    /// The title is shown as it is, with no Markdown and no translation.
    public init(_ title: String, symbol: Symbols, in place: AgentSignCore.Icon.Place = .text) {
        self.init { Text(verbatim: title) } icon: { AgentSignCore.Icon(symbol, place) }
    }
}

extension Image {
    /// For a view that takes only an `Image`. It has the size of a text icon and does not grow, so
    /// everywhere else use `Icon`.
    public init(_ symbol: Symbols) {
        guard symbol.isOwn else { self.init(systemName: symbol.rawValue); return }
        let size = Icon.metrics(.text).size, side = (size * 1.25).rounded(.up)
        self = Image(size: CGSize(width: side, height: side)) { context in
            context.fill(Glyph(symbol, size: size).path(in: CGRect(x: 0, y: 0, width: side, height: side)), with: .color(.black))
        }.renderingMode(.template)
    }
}

#if os(macOS)
extension Symbols {
    /// For AppKit: a toolbar and a menu. It takes the color of its place. An SF Symbol is drawn into a
    /// picture too, because a toolbar gives a symbol its own size and then the row has two sizes.
    public func picture(size: CGFloat) -> NSImage? {
        let settings = NSImage.SymbolConfiguration(pointSize: size, weight: .medium, scale: .medium)
        let symbol = isOwn ? nil : NSImage(systemSymbolName: rawValue, accessibilityDescription: nil)?.withSymbolConfiguration(settings)
        guard isOwn || symbol != nil else { return nil }
        let side = (size * 1.3).rounded(.up)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            if let symbol {
                let box = symbol.size
                symbol.draw(in: NSRect(x: rect.midX - box.width / 2, y: rect.midY - box.height / 2, width: box.width, height: box.height))
                return true
            }
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            // The grid of our shapes counts down.
            context.translateBy(x: 0, y: rect.height)
            context.scaleBy(x: 1, y: -1)
            context.addPath(Glyph(self, size: size).path(in: rect).cgPath)
            context.fillPath()
            return true
        }
        image.isTemplate = true
        return image
    }
}
#endif
#endif
