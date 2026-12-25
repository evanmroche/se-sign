import AgentSignCore
import SwiftUI

/// A row of a list: a mark or a symbol in the lead column, a title, a gray second line, and a short text at
/// the trailing edge, which goes under the others in large text.
struct ListRow: View {
    enum Lead {
        case mark(Tone)
        case symbol(Symbols)
        /// By its system name, as the models of a request give it.
        case symbolName(Symbols)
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
                Icon(.opensPage, .accessory, color: Color(uiColor: .tertiaryLabel))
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
        case .symbol(let s): Icon(s, .row, color: Theme.Ink.secondary)
        case .symbolName(let s): Icon(s, .row, color: Theme.Ink.secondary)
        case .action(let s): Icon(s, .row, color: Theme.Ink.link)
        case .none: EmptyView()
        }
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
