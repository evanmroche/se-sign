import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif

/// The programs that led to a request, the first one first: small quiet pills with a chevron between
/// them. They wrap as whole pills. In large text they stand in a column. The names are claims.
public struct ProgramChain {
    /// The most pills with details off, and the most characters of a name in one.
    static let most = 4, maxName = 24

    let programs: [Claim]
    let all: Bool

    /// `all`: every program, with its whole name.
    public init(_ programs: [Claim], all: Bool = false) {
        self.programs = programs
        self.all = all
    }

    /// Cut in the middle: a name often ends in what tells it from another one.
    static func short(_ name: String) -> String {
        guard name.count > maxName else { return name }
        let half = (maxName - 1) / 2
        return "\(name.prefix(maxName - 1 - half))…\(name.suffix(half))"
    }

    /// The text of each pill. The last one can be "+2".
    static func pills(_ programs: [Claim], all: Bool) -> [String] {
        let shown = (all ? programs[...] : programs.prefix(most)).map { all ? $0.text : short($0.text) }
        return shown + (shown.count < programs.count ? ["+\(programs.count - shown.count)"] : [])
    }

    /// "Started by agent, which ran bash, which ran ssh."
    static func spoken(_ programs: [Claim], all: Bool) -> String {
        let shown = all ? programs[...] : programs.prefix(most)
        let more = programs.count - shown.count
        return "Started by \(shown.map(\.text).joined(separator: ", which ran "))" + (more > 0 ? ", and \(more) more." : ".")
    }
}

#if canImport(SwiftUI)
extension ProgramChain: View {
    public var body: some View { Pills(names: Self.pills(programs, all: all), spoken: Self.spoken(programs, all: all)) }

    private struct Pills: View {
        @Environment(\.dynamicTypeSize) private var size
        @Environment(\.increasedContrast) private var more
        let names: [String]
        let spoken: String

        var body: some View {
            let column = size.isAccessibilitySize
            let layout = column ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.xs)) : AnyLayout(WrappingRow(gap: Theme.Space.xs))
            layout {
                ForEach(names.indices, id: \.self) { i in
                    let next = i < names.count - 1
                    if column {
                        pill(names[i], isFirst: i == 0)
                        if next { chevron(.ranBelow).padding(.leading, Theme.Space.m) }
                    } else {
                        // The chevron stays with the pill before it, so a line never starts with one.
                        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
                            pill(names[i], isFirst: i == 0)
                            if next { chevron(.ran) }
                        }
                    }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: spoken))
        }

        /// An outline and gray words: a button of the card has a fill.
        private func pill(_ name: String, isFirst: Bool) -> some View {
            Text(verbatim: name)
                .textRole(.note)
                .fontWeight(isFirst ? .semibold : .regular)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Theme.Space.s)
                .padding(.vertical, 2)
                .overlay(RoundedRectangle(cornerRadius: Theme.Space.s, style: .continuous).strokeBorder(more ? Theme.controlBorder : Theme.hairline))
        }

        private func chevron(_ s: Symbols) -> some View {
            Image(s).textRole(.note).imageScale(.small)
        }
    }
}

/// Views in a row that go on in the next line, each one whole.
struct WrappingRow: Layout {
    let gap: CGFloat

    private func places(_ width: CGFloat, _ subviews: Subviews) -> (points: [CGPoint], size: CGSize) {
        var points: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let s = view.sizeThatFits(.init(width: width, height: nil))
            if x > 0, x + s.width > width {
                x = 0
                y += line + gap
                line = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += s.width + gap
            line = max(line, s.height)
            widest = max(widest, x - gap)
        }
        return (points, CGSize(width: widest, height: y + line))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        places(proposal.width ?? .infinity, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, p) in zip(subviews, places(bounds.width, subviews).points) {
            view.place(at: CGPoint(x: bounds.minX + p.x, y: bounds.minY + p.y), proposal: .init(width: bounds.width, height: nil))
        }
    }

    /// The label beside the row stands on the line of the first one.
    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGFloat? {
        guard guide == .firstTextBaseline, let first = subviews.first else { return nil }
        return bounds.minY + first.dimensions(in: .init(width: bounds.width, height: nil))[.firstTextBaseline]
    }
}
#endif
