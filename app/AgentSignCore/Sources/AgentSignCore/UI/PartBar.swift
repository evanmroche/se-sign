#if canImport(SwiftUI)
import SwiftUI

/// How far one update is: one segment for each part, in the order of the rows. It has one color in every
/// state, because the mark and the words say what is wrong. VoiceOver skips it: the title says "2 of 4 done".
public struct PartBar: View {
    @Environment(\.lessMotion) private var lessMotion
    private let parts: [Double]
    static let most = 12

    /// Each part from 0 to 1.
    public init(_ parts: [Double]) { self.parts = Self.segments(parts) }

    /// Too many segments would be dots, so then one bar shows how many parts are done.
    static func segments(_ parts: [Double]) -> [Double] {
        let safe = parts.map { min(max($0, 0), 1) }
        return safe.count > most ? [Double(safe.filter { $0 == 1 }.count) / Double(safe.count)] : safe
    }

    public var body: some View {
        HStack(spacing: Theme.Space.xs) {
            ForEach(parts.indices, id: \.self) { i in
                GeometryReader { g in
                    Theme.Fill.neutral.overlay(alignment: .leading) { Theme.Ink.link.frame(width: g.size.width * parts[i]) }
                }
                .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            }
        }
        .frame(height: 6)
        .animation(lessMotion ? nil : .easeOut(duration: 0.25), value: parts)
        .accessibilityHidden(true)
    }
}
#endif
