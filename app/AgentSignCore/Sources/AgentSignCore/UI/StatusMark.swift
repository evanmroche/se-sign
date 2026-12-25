#if canImport(SwiftUI)
import SwiftUI

/// The state of a relay, a key, or a part. The shape carries the meaning, and the color only helps.
/// A word always stands beside the mark, so VoiceOver skips it. For a mark with no word, set `alone`.
/// All sizes grow with the text beside them.
public struct StatusMark: View {
    public enum Level: CaseIterable, Sendable {
        case ok, off, checking, notice, danger

        public var color: Color {
            switch self {
            case .ok: return Theme.Dot.ok
            case .off, .checking: return Theme.Dot.idle
            case .notice: return Theme.Dot.warning
            case .danger: return Theme.Dot.danger
            }
        }

        public var symbol: Symbols {
            switch self {
            case .ok: return .working
            case .off: return .off
            case .checking: return .checking
            case .notice: return .notice
            case .danger: return .danger
            }
        }

        /// What VoiceOver says when no word stands beside the mark.
        public var spoken: String {
            switch self {
            case .ok: return "Working"
            case .off: return "Off"
            case .checking: return "Checking"
            case .notice: return "Needs attention"
            case .danger: return "Problem"
            }
        }
    }

    public enum Place: CaseIterable, Sendable {
        /// In a list row, centered in the lead column.
        case row
        /// Beside the large status text at the top of a page, at the left edge.
        case title
        /// In the menu of the Mac.
        case menu
    }

    /// The width of a mark, before it grows with the text.
    public static func size(_ level: Level, in place: Place) -> CGFloat {
        #if os(macOS)
        let mac = true
        #else
        let mac = false
        #endif
        switch level {
        case .ok, .off: return 9
        case .checking: return place == .menu ? 12 : (place == .title ? 16 : 13)
        case .notice, .danger:
            switch place {
            case .menu: return 12
            case .row: return mac ? 14 : 16
            case .title: return mac ? 16 : 19
            }
        }
    }

    private let level: Level
    private let alone: Bool
    @ScaledMetric private var size: CGFloat
    @ScaledMetric private var line: CGFloat
    @ScaledMetric private var column: CGFloat
    /// From the baseline of the text to the middle of its capitals.
    @ScaledMetric private var lift: CGFloat

    public init(_ level: Level, in place: Place = .row, alone: Bool = false) {
        self.level = level
        self.alone = alone
        let text: Font.TextStyle = place == .title ? .title3 : .body
        let size = Self.size(level, in: place)
        #if os(macOS)
        let textSize: CGFloat = place == .title ? 16 : 13
        #else
        let textSize: CGFloat = place == .title ? 20 : 17
        #endif
        _size = ScaledMetric(wrappedValue: size, relativeTo: text)
        _line = ScaledMetric(wrappedValue: 2, relativeTo: text)
        _column = ScaledMetric(wrappedValue: place == .row ? Theme.Size.leadColumn : size, relativeTo: text)
        _lift = ScaledMetric(wrappedValue: textSize * 0.35, relativeTo: text)
    }

    public var body: some View {
        shape
            .frame(width: size, height: size)
            .frame(width: column)
            // In a row with more than one line, the mark stays beside the first one.
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + lift }
            .accessibilityElement()
            .accessibilityLabel(level.spoken)
            .accessibilityHidden(!alone)
    }

    @ViewBuilder private var shape: some View {
        switch level {
        // Drawn here, because a symbol has its own margin and a thinner line, too faint at this size.
        case .ok: Circle().fill(level.color)
        case .off: Circle().strokeBorder(level.color, lineWidth: line)
        case .checking:
            // Ten round dots on the middle of the line.
            let dash = [0, .pi * (size - line) / 10]
            Circle().strokeBorder(level.color, style: StrokeStyle(lineWidth: line, lineCap: .round, dash: dash))
        case .notice, .danger:
            Image(level.symbol).resizable().scaledToFit().foregroundStyle(level.color)
        }
    }
}
#endif
