#if os(macOS)
import AgentSignCore
import AppKit
import SwiftUI

extension Theme {
    /// The sizes of the desk window.
    enum Desk {
        static let window = CGSize(width: 760, height: 520), smallest = CGSize(width: 680, height: 440)
        static let sidebar: CGFloat = 190
        /// The content of the window starts under it.
        static let titleBar: CGFloat = 32
        /// Long lines are hard to read, so a page grows no wider than this.
        static let page: CGFloat = 760
        /// The column for the labels of an open row.
        static let factLabel: CGFloat = 96
        /// From the edge of a group to the text of its rows.
        static let textEdge = Theme.rowPadding.leading + Theme.Size.leadColumn + Theme.Size.leadGap
        /// The room of the arrow at the end of a row, with its gap.
        static let chevron: CGFloat = 8 + Theme.Space.m
    }

    /// The groups of a grouped form on the Mac, as in System Settings.
    static let group = Color(nsColor: .quaternarySystemFill)
}

/// A page of the window: its title, at most one button, and groups of rows. `rows`: the IDs of the
/// rows that open, in their order, for the arrow keys.
struct DeskPage<Action: View, Top: View, Content: View>: View {
    @FocusState private var focused: String?
    /// The width that the scroll bar leaves. The title takes the same, so that both have the same edges.
    @State private var width: CGFloat?
    private let title: String
    private let rows: [String]
    private let action: Action
    private let top: Top
    private let content: Content

    /// `top`: stays under the title while the content scrolls.
    init(_ title: String, rows: [String] = [], @ViewBuilder content: () -> Content, @ViewBuilder action: () -> Action, @ViewBuilder top: () -> Top) {
        self.top = top()
        self.title = title
        self.rows = rows
        self.action = action()
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Space.m) {
                Text(verbatim: Theme.drawnName(title)).textRole(.pageTitle)
                    .lineLimit(1)
                    .accessibilityLabel(Text(verbatim: title))
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                action
            }
            .frame(minHeight: Theme.Size.hitArea)
            .padding(.bottom, Theme.Space.m)
            .modifier(PageWidth())
            .frame(width: width)
            .frame(maxWidth: .infinity, alignment: .leading)
            if Top.self != EmptyView.self {
                top.padding(.bottom, Theme.Space.l).modifier(PageWidth()).frame(width: width).frame(maxWidth: .infinity, alignment: .leading)
            }
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Space.xl) { content }
                        .padding(.bottom, Theme.Space.xl)
                        .modifier(PageWidth())
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                }
                .environment(\.rowFocus, RowFocus(focused: $focused) { from, step in
                    guard let i = rows.firstIndex(of: from), rows.indices.contains(i + step) else { return }
                    scroll.scrollTo(rows[i + step])
                    focused = rows[i + step]
                })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

extension DeskPage where Top == EmptyView {
    init(_ title: String, rows: [String] = [], @ViewBuilder content: () -> Content, @ViewBuilder action: () -> Action) {
        self.init(title, rows: rows, content: content, action: action) { EmptyView() }
    }
}

extension DeskPage where Action == EmptyView, Top == EmptyView {
    init(_ title: String, rows: [String] = [], @ViewBuilder content: () -> Content) {
        self.init(title, rows: rows, content: content, action: { EmptyView() }, top: { EmptyView() })
    }
}

private struct PageWidth: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(.horizontal, Theme.Space.xl).frame(maxWidth: Theme.Desk.page).frame(maxWidth: .infinity)
    }
}

/// Rows on one surface, with a gray title over it.
struct DeskGroup<Content: View>: View {
    private let title: String?
    private let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Size.groupHeaderGap) {
            if let title {
                Text(verbatim: title).textRole(.groupHeader).accessibilityAddTraits(.isHeader).padding(.leading, Theme.rowPadding.leading)
            }
            // Lazy, because a day of the history can have 500 rows.
            LazyVStack(alignment: .leading, spacing: 0) { content }
                .background(Theme.group, in: RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
        }
    }
}

/// The line between two rows of a group. It starts at the text. After an open row it has the full
/// width, so that the end of its facts is clear.
struct RowLine: View {
    var full = false
    var body: some View {
        Hairline().padding(.leading, full ? 0 : Theme.Desk.textEdge).padding(.trailing, full ? 0 : Theme.rowPadding.trailing)
    }
}

/// The rows of a list, with their lines.
struct DeskRows<Item, Row: View>: View {
    @EnvironmentObject private var navigation: DeskNavigation
    let items: [Item]
    let id: (Item) -> String
    @ViewBuilder let row: (Item) -> Row

    init(_ items: [Item], id: @escaping (Item) -> String, @ViewBuilder row: @escaping (Item) -> Row) {
        self.items = items
        self.id = id
        self.row = row
    }

    var body: some View {
        ForEach(Array(items.enumerated()), id: \.offset) { i, item in
            VStack(spacing: 0) {
                if i > 0 { RowLine(full: navigation.open.contains(id(items[i - 1]))) }
                row(item)
            }
        }
    }
}

/// A page or a group with nothing in it.
struct EmptyPage: View {
    let symbol: Symbols
    let title: String
    let text: String

    var body: some View {
        VStack(spacing: Theme.Space.xs) {
            Image(symbol).font(.system(size: 30)).foregroundStyle(Theme.Dot.idle).accessibilityHidden(true).padding(.bottom, Theme.Space.xs)
            Text(verbatim: title).textRole(.resultTitle)
            Text(verbatim: text).textRole(.note)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.top, 100)
        .accessibilityElement(children: .combine)
    }
}

enum DeskPasteboard {
    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}

// MARK: - For the pages that do not use the rows above yet

/// A group with plain rows.
struct DeskSection<Content: View>: View {
    let title: String?
    let content: Content
    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View { DeskGroup(title) { content } }
}

/// One row of a grouped list.
struct DeskRow<Content: View>: View {
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.rowPadding)
    }
}

/// A monospaced value, such as a URL or a fingerprint, with a copy button.
struct MonoLine: View {
    let text: String
    var copies: String?

    var body: some View {
        HStack(spacing: 6) {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Button {
                DeskPasteboard.copy(copies ?? text)
            } label: {
                Image(systemName: "doc.on.doc").font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Copy")
        }
    }
}

extension DeskSnapshot.RelayInfo {
    var color: Color {
        switch reachable {
        case true?: return Theme.online
        case false?: return Theme.warning
        case nil: return Theme.idle
        }
    }
}
#endif
