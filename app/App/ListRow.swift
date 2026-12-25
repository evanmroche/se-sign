import AgentSignCore
import SwiftUI

/// A row of a list: a mark or a symbol in the lead column, a title, a gray second line, and a short text at
/// the trailing edge, which goes under the others in large text.
struct ListRow: View {
    enum Lead {
        case mark(Tone)
        case symbol(Symbols)
        /// By its system name, as the models of a request give it.
        case symbolName(String)
        /// For a row that does something.
        case action(Symbols)
        case none
    }

    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric(relativeTo: .body) private var column: CGFloat = Theme.Size.leadColumn
    let lead: Lead
    let title: String
    var second: String?
    var trailing: String?
    var isStrong = false
    /// A row that opens a sheet has no chevron of the system.
    var opens = false

    var body: some View {
        HStack(spacing: Theme.Size.leadGap) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Size.leadGap) {
                leadView
                words
                if !size.isAccessibilitySize, let trailing { trailingText(trailing) }
            }
            if opens {
                // In the middle, as the system draws it.
                Image(.opensPage).font(TextRole.note.font()).fontWeight(.semibold).foregroundStyle(Color(uiColor: .tertiaryLabel)).accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 1) {
            NameText(title).textRole(.row, color: isAction ? Theme.Ink.link : nil).fontWeight(isStrong ? .semibold : nil)
            if let second { NameText(second).textRole(.note) }
            if size.isAccessibilitySize, let trailing { trailingText(trailing) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    private var isAction: Bool { if case .action = lead { return true } else { return false } }

    private func trailingText(_ s: String) -> some View {
        Text(verbatim: s).textRole(.value, color: Theme.Ink.secondary).monospacedDigit()
    }

    @ViewBuilder private var leadView: some View {
        switch lead {
        case .mark(let tone): if let level = StatusMark.Level(tone) { StatusMark(level) } else { Color.clear.frame(width: column, height: 1) }
        case .symbol(let s): symbol(s.rawValue, Theme.Ink.secondary)
        case .symbolName(let s): symbol(s, Theme.Ink.secondary)
        case .action(let s): symbol(s.rawValue, Theme.Ink.link)
        case .none: EmptyView()
        }
    }

    private func symbol(_ s: String, _ color: Color) -> some View {
        LeadSymbol(name: s, color: color, column: column)
    }
}

/// A symbol in its column. A wide one, as the one for commits, gets smaller, so it never touches the text.
struct LeadSymbol: View {
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 17
    @ScaledMetric(relativeTo: .body) private var lift: CGFloat = 6
    let name: String
    let color: Color
    let column: CGFloat

    var body: some View {
        Image(systemName: name).resizable().scaledToFit().fontWeight(.medium).foregroundStyle(color)
            .frame(width: min(side * 1.15, column), height: side)
            .frame(width: column)
            // The middle of the symbol is at the middle of the capitals.
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + lift }
            .accessibilityHidden(true)
    }
}

/// The gray title over a group of a list.
struct ListHeader: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(verbatim: text).textRole(.groupHeader).textCase(nil).accessibilityAddTraits(.isHeader)
    }
}
