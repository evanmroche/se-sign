import AgentSignCore
import SwiftUI
import UIKit

// The parts of the pages behind the home screen. A page takes plain values and closures, so that a
// sample needs no relay, no key and no clock.

/// A list with the look and the title of every page.
struct PageList<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    let title: String
    var isInline = false
    /// What the page says when it has no rows.
    var empty: (symbol: Symbols, words: Words)?
    @ViewBuilder let content: Content

    var body: some View {
        // iOS cuts a long title in the largest text, so the page draws it then.
        let ownTitle = !isInline && size.isAccessibilitySize
        List {
            if ownTitle { BareSection { NameText(title).textRole(.pageTitle).accessibilityAddTraits(.isHeader) } }
            // Over the page it would cover the title.
            if ownTitle, let empty { BareSection { EmptyPage(symbol: empty.symbol, words: empty.words) } }
            content
        }
        .overlay { if !ownTitle, let empty { EmptyPage(symbol: empty.symbol, words: empty.words) } }
        .listStyle(.insetGrouped)
        .listSectionSpacing(Theme.Space.xl)
        // A list with no rows would be white.
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .contentMargins(.top, isInline || ownTitle ? Theme.Space.s : Theme.Space.m, for: .scrollContent)
        .navigationTitle(Text(verbatim: ownTitle ? "" : title))
        .navigationBarTitleDisplayMode(isInline || ownTitle ? .inline : .large)
        .tint(Theme.Ink.link)
    }
}

/// The gray text under a group.
struct ListFooter: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View { NameText(text).textRole(.note) }
}

/// Text on the bare page, between the groups. The list cuts the round corners of a group also from this row,
/// so the content stays away from them.
struct BareRow<Content: View>: View {
    var insets = EdgeInsets(top: Theme.Space.m, leading: Theme.Space.xs, bottom: Theme.Space.m, trailing: Theme.Space.xs)
    @ViewBuilder let content: Content

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .listRowInsets(insets)
    }
}

/// The same as a group of its own, close to the groups around it.
struct BareSection<Content: View>: View {
    var insets: EdgeInsets?
    @ViewBuilder let content: Content

    var body: some View {
        Section { if let insets { BareRow(insets: insets) { content } } else { BareRow { content } } }
            .listSectionSpacing(Theme.Space.s)
    }
}

/// A label and a value. The value goes under the label when there is no room. Touch and hold copies it.
struct FactLineRow: View {
    @Environment(\.dynamicTypeSize) private var size
    let fact: FactLine

    init(_ fact: FactLine) { self.fact = fact }

    var body: some View {
        // A fingerprint or an ID never stands beside its label.
        let isLong = size.isAccessibilitySize || (fact.mono && fact.value.count > 32)
        Group {
            if isLong {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
                        label
                        Spacer(minLength: 0)
                        value
                    }
                    stacked
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .contextMenu { Button("Copy") { UIPasteboard.general.string = fact.value } }
        .speaks("\(fact.label), \(fact.value)" + (fact.isBad ? ", problem" : ""))
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 2) {
            label
            value.fixedSize(horizontal: false, vertical: true)
        }
    }

    private var label: some View { Text(verbatim: fact.label).textRole(.row) }

    @ViewBuilder private var value: some View {
        let ink = fact.isBad ? Theme.Ink.danger : Theme.Ink.secondary
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            if fact.isBad { Icon(.danger, .text, color: Theme.Dot.danger) }
            if fact.mono, fact.value.count > 32, !fact.value.contains(" ") {
                MachineText(fact.value).foregroundStyle(ink)
            } else {
                Text(verbatim: fact.value).textRole(fact.mono ? .note : .value, mono: fact.mono, color: ink)
            }
        }
    }
}

/// A row that does something. Red when it takes something away.
struct ActionRow: View {
    let title: String
    var symbol: Symbols?
    var isDestructive = false
    let action: () -> Void

    init(_ title: String, _ symbol: Symbols? = nil, isDestructive: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.isDestructive = isDestructive
        self.action = action
    }

    var body: some View {
        Button(role: isDestructive ? .destructive : nil, action: action) {
            if let symbol {
                ListRow(lead: .action(symbol), title: title)
            } else {
                NameText(title).textRole(.row, color: isDestructive ? Theme.Ink.danger : Theme.Ink.link)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// A state with its mark.
struct StateRow: View {
    let line: StateLine
    var opens = false

    var body: some View {
        ListRow(lead: line.tone == .plain ? .none : .mark(line.tone), title: line.title, second: line.text, opens: opens)
            .accessibilityElement(children: .combine)
    }
}

/// `Reported details` between the groups, on the bare page and beside its rule.
struct ClaimsSection: View {
    let claims: [ClaimRow]

    var body: some View {
        BareSection { ReportedDetails(claims) }
    }
}

/// One step that the owner does by hand: a number, what to do, the commands, and at most one button.
struct StepRow: View {
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric(relativeTo: .headline) private var circle: CGFloat = 28
    let number: Int
    let step: HelpStep
    var button: String?
    var action: () -> Void = {}

    var body: some View {
        let large = size.isAccessibilitySize
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
            if !large { mark }
            VStack(alignment: .leading, spacing: 2) {
                NameText(large ? "\(number). \(step.title)" : step.title).textRole(.button)
                    .accessibilityLabel(Text(verbatim: "Step \(number). \(step.title)"))
                if let text = step.text { NameText(text).textRole(.value, color: Theme.Ink.secondary) }
                ForEach(step.commands) { c in
                    if let lead = c.lead { NameText(lead).textRole(.value, color: Theme.Ink.secondary).padding(.top, Theme.Space.s) }
                    CommandRow(c.line, isInRow: true).padding(.top, c.lead == nil ? Theme.Space.s : Theme.Space.xs)
                }
                if !step.values.isEmpty { values.padding(.top, Theme.Space.s) }
                if let button { SheetButton(button, action: action).padding(.top, Theme.Space.s) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, Theme.Space.xs)
        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
    }

    /// What stands for what in the command.
    private var values: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            ForEach(step.values) { v in
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: v.example).textRole(.note, mono: true, color: Theme.Ink.primary)
                        .accessibilityLabel(Text(verbatim: v.example))
                    NameText(v.meaning).textRole(.note)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// The first one is filled: start here.
    private var mark: some View {
        Text(verbatim: "\(number)")
            .textRole(.noticeTitle, color: number == 1 ? Theme.Fill.onStrong : Theme.Ink.primary)
            .frame(width: circle, height: circle)
            .background { if number == 1 { Circle().fill(Theme.Fill.strong) } else { Circle().strokeBorder(Theme.controlBorder, lineWidth: 1.5) } }
            .accessibilityHidden(true)
    }
}
