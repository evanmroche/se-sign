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
    /// The whole width of the page. The content keeps it when a scroll bar takes some of it: the bar then
    /// stands in the margin, and no edge moves.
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
            if Top.self != EmptyView.self {
                top.padding(.bottom, Theme.Space.l).modifier(PageWidth())
            }
            // Not before the width is known. A list that changes its width while it opens can stay scrolled.
            if let width {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: Theme.Space.xl) { content }
                            .padding(.bottom, Theme.Space.xl)
                            .modifier(PageWidth())
                            .frame(width: width)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    }
                    .environment(\.rowFocus, RowFocus(focused: $focused) { from, step in
                        guard let i = rows.firstIndex(of: from), rows.indices.contains(i + step) else { return }
                        scroll.scrollTo(rows[i + step])
                        focused = rows[i + step]
                    })
                }
            }
        }
        // The window asks for the least size with no width, and a text over the list is then very high.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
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
    /// Only the way out of here, if it is not the button.
    var text: String?
    /// The one thing to do here.
    var button: String?
    var action: () -> Void = {}

    var body: some View {
        VStack(spacing: Theme.Space.l) {
            words
            if let button { Button(action: action) { Text(verbatim: button) }.buttonStyle(.borderedProminent).tint(Theme.Fill.accent) }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 100)
    }

    private var words: some View {
        VStack(spacing: Theme.Space.xs) {
            Icon(symbol, .empty, color: Theme.Dot.idle).padding(.bottom, Theme.Space.xs)
            Text(verbatim: title).textRole(.resultTitle)
            if let text { Text(verbatim: text).textRole(.note) }
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
    }
}

enum DeskPasteboard {
    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}

// MARK: - Sheets

/// A sheet of the window: what it is about, one sentence, and a content that ends with its buttons.
struct DeskSheet<Content: View>: View {
    private let title: String
    private let text: String?
    private let content: Content

    init(_ title: String, _ text: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.text = text
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                NameText(title).textRole(.status).accessibilityAddTraits(.isHeader)
                if let text { NameText(text).textRole(.value, color: Theme.Ink.secondary) }
            }
            content
        }
        .modifier(SheetSize())
    }
}

/// For a form that has its own title.
struct SheetSize: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(Theme.Size.cardPadding).frame(width: Theme.Size.trustSheetWidth, alignment: .leading)
            // The surfaces of the shared forms stand out on this color, as on the card.
            .background(Theme.cardPage)
    }
}

/// Something to look at before the owner goes on: amber, with its mark.
struct NoticeNote: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Icon(.notice, .text, color: Theme.Dot.warning)
            NameText(text)
        }
        .textRole(.value, color: Theme.Ink.warning)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The radio buttons of the system have another blue, and no ring that shows.
struct RadioMark: View {
    let isOn: Bool

    var body: some View {
        ZStack {
            Circle().fill(isOn ? Theme.Fill.accent : .clear)
            if isOn { Circle().fill(Theme.Fill.onAccent).padding(5) } else { Circle().strokeBorder(Theme.controlBorder, lineWidth: 1.5) }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

/// One of a few choices.
struct RadioRow<Label: View>: View {
    let isOn: Bool
    let choose: () -> Void
    @ViewBuilder let label: Label

    var body: some View {
        Button(action: choose) {
            HStack(spacing: Theme.Size.leadGap) {
                RadioMark(isOn: isOn).frame(width: Theme.Size.leadColumn)
                label.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .buttonStyle(PressStyle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// How the work of a sheet ended. `tryAgain`: goes back to the step that failed. `button`: the last one.
struct SheetEnd<More: View>: View {
    private let words: Words
    private let tryAgain: (() -> Void)?
    private let close: () -> Void
    private let button: String
    private let more: More

    init(_ words: Words, button: String? = nil, tryAgain: (() -> Void)? = nil, close: @escaping () -> Void, @ViewBuilder more: () -> More) {
        self.words = words
        self.tryAgain = tryAgain
        self.close = close
        self.button = button ?? (words.tone == .danger ? "Close" : "Done")
        self.more = more()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            ResultLine(sheet: words)
            more
            HStack(spacing: Theme.Space.s) {
                Spacer(minLength: 0)
                if let tryAgain {
                    Button("Close", action: close).keyboardShortcut(.cancelAction)
                    Button("Try again", action: tryAgain).mainButton()
                } else {
                    Button(action: close) { Text(verbatim: button) }.mainButton()
                }
            }
        }
    }
}

extension SheetEnd where More == EmptyView {
    init(_ words: Words, button: String? = nil, tryAgain: (() -> Void)? = nil, close: @escaping () -> Void) {
        self.init(words, button: button, tryAgain: tryAgain, close: close) { EmptyView() }
    }
}

/// Copies a public key, and says so for a moment.
struct CopyKeyButton: View {
    @State private var copies = 0
    @State private var copied = false
    let publicKey: String

    var body: some View {
        Button {
            DeskPasteboard.copy(publicKey)
            copies += 1
        } label: {
            // The longer text keeps its room, so nothing beside it moves.
            ZStack {
                Label("Copy public key", symbol: .copy).opacity(copied ? 0 : 1)
                Label("Copied", symbol: .copied).opacity(copied ? 1 : 0)
            }
        }
        .accessibilityLabel(copied ? "Copied" : "Copy public key")
        .task(id: copies) {
            guard copies > 0 else { return }
            copied = true
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if !Task.isCancelled { copied = false }
        }
    }
}
#endif
