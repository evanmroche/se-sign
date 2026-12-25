#if canImport(SwiftUI)
import SwiftUI

// What this device checked stands on a raised surface. What only the relay says stands beside a
// rule, on the bare page. `FactGroup` takes a `CheckedRow` and `ClaimGroup` a `ClaimRow`, so the
// compiler keeps the two apart.

public extension View {
    /// One element for VoiceOver, with this text in place of the parts of the view. It is a text: an element
    /// that is nothing in particular counts as a control.
    func speaks(_ text: String) -> some View {
        accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: text)).accessibilityAddTraits(.isStaticText)
    }
}

/// A sentence of ours that can hold the name of a relay or a host. The name does not break at its
/// hyphen. VoiceOver gets the real text.
public struct NameText: View {
    @Environment(\.dynamicTypeSize) private var size
    let text: String
    public init(_ text: String) { self.text = text }

    public var body: some View {
        // In the largest text a name has no room on one line, and a break inside a word is worse.
        Text(verbatim: Theme.drawnName(text, breaks: size.isAccessibilitySize))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(Text(verbatim: text))
    }
}

/// A whole text of any length. The relay can send a megabyte, and one text view of that size stops
/// the app, so a very long text is drawn in pieces, and only those on the screen.
struct LongText: View {
    /// The most characters and lines of one piece.
    static let maxCharacters = 2000, maxLines = 50
    @Environment(\.dynamicTypeSize) private var size
    let pieces: [String]

    init(_ text: String) { self.init(lines: [text]) }
    init(lines: [String]) { pieces = Self.pieces(lines) }

    var body: some View {
        if pieces.count == 1 {
            piece(pieces[0])
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(pieces.indices, id: \.self) { piece(pieces[$0]) }
            }
        }
    }

    private func piece(_ s: String) -> some View {
        // An empty text has no height.
        Text(verbatim: s.isEmpty ? " " : Self.breakable(s, over: size.isAccessibilitySize ? 12 : 24, signed: size >= .xLarge ? 12 : 24))
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(Text(verbatim: s))
    }

    /// Lets a word of more than `n` characters break without a sign. Left alone, the text system adds a
    /// hyphen, and the owner would read a mark that is not in the text. For drawing only.
    /// `signed`: the same for a word with signs, such as an address.
    static func breakable(_ text: String, over n: Int, signed: Int? = nil) -> String {
        let signed = signed ?? n
        guard text.utf8.count > min(n, signed) else { return text }
        var out = "", word = "", length = 0
        func flush() {
            // After a sign such as "@" or "/" first. Between all letters only when there is none, and
            // never in a script that joins its letters.
            let signs = word.contains { "@./-_:".contains($0) }
            if length <= (signs ? signed : n) { out += word; return }
            for c in word {
                out.append(c)
                if signs ? "@./-_:".contains(c) : c.isASCII { out += "\u{200B}" }
            }
        }
        for c in text {
            if c == " " || c == "\n" {
                flush()
                out.append(c)
                word = ""
                length = 0
            } else {
                word.append(c)
                length += 1
            }
        }
        flush()
        return out
    }

    /// Every character is in one piece, in its order. A piece ends at the end of a line, or, in a
    /// very long line, after a space.
    static func pieces(_ lines: [String]) -> [String] {
        var out: [String] = [], now: [String] = [], size = 0
        func flush() {
            guard !now.isEmpty else { return }
            out.append(now.joined(separator: "\n"))
            now = []
            size = 0
        }
        for line in lines {
            var rest = line[...]
            while rest.utf8.count > maxCharacters, let end = rest.index(rest.startIndex, offsetBy: maxCharacters, limitedBy: rest.endIndex), end < rest.endIndex {
                flush()
                let cut = rest[..<end].lastIndex(of: " ").map(rest.index(after:)) ?? end
                out.append(String(rest[..<cut]))
                rest = rest[cut...]
            }
            if now.count >= maxLines || size + rest.utf8.count >= maxCharacters { flush() }
            now.append(String(rest))
            size += rest.utf8.count + 1
        }
        flush()
        return out.isEmpty ? [""] : out
    }
}

/// The hit area of a small control: at least as large as the device wants it, with no change of the layout.
public struct HitArea: Shape {
    private let margin: CGFloat
    public init(margin: CGFloat = 0) { self.margin = margin }

    public func path(in r: CGRect) -> Path {
        func inset(_ side: CGFloat) -> CGFloat { min(-margin, (side - Theme.Size.hitArea) / 2, 0) }
        return Path(r.insetBy(dx: inset(r.width), dy: inset(r.height)))
    }
}

/// A link on the card: "Show all", "Show details". Its hit area is larger than its text.
struct CardLink: View {
    let text: String
    var identifier: String?
    var isFocused = false
    /// The chevron of the details, turned when they are on.
    var chevron: Bool?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.xs) {
                // "Hide details" takes the place of "Show details" at once, and moves with the card.
                Text(verbatim: text).contentTransition(.identity).fixedSize(horizontal: false, vertical: true)
                if let chevron {
                    Icon(.unfold, .accessory).rotationEffect(.degrees(chevron ? 180 : 0))
                }
            }
            .textRole(.value, color: Theme.Ink.link)
            .fontWeight(.medium)
            .contentShape(HitArea(margin: Theme.Space.m))
        }
        .buttonStyle(DimStyle())
        .modifier(FocusRing(isOn: isFocused, radius: Theme.Space.xs))
        .accessibilityIdentifier(identifier ?? "card.link")
    }
}

/// Only gets lighter while it is pressed. The label brings its own hit area.
public struct DimStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? Theme.Opacity.pressed : 1)
    }
}

/// The ring of the control that has the keyboard.
struct FocusRing: ViewModifier {
    let isOn: Bool
    let radius: CGFloat

    func body(content: Content) -> some View {
        let gap: CGFloat = 2, line: CGFloat = 2
        content.overlay {
            if isOn {
                RoundedRectangle(cornerRadius: radius + gap + line, style: .continuous)
                    .strokeBorder(Theme.Ink.link, lineWidth: line)
                    .padding(-gap - line)
            }
        }
    }
}

/// With Increase Contrast, a raised surface gets a border.
struct ContrastBorder: ViewModifier {
    @Environment(\.increasedContrast) private var more
    let radius: CGFloat

    func body(content: Content) -> some View {
        content.overlay {
            if more { RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Theme.controlBorder) }
        }
    }
}

/// The raised surface of everything that this device checked.
struct CheckedSurface<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous)
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.cardSurface)
            // Stacked accents stay inside.
            .clipShape(shape)
            .modifier(ContrastBorder(radius: Theme.Radius.block))
    }
}

/// The gray title over a group.
struct GroupHeader: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        NameText(text).textRole(.groupHeader).accessibilityAddTraits(.isHeader)
    }
}

/// A label and its value. Only `FactRow` and `ClaimGroup` use it.
private struct RowBody: View {
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric(relativeTo: .footnote) private var scale: CGFloat = 1
    let label: String
    let value: CutText
    var second: String?
    let mono: Bool
    /// The value is a name of ours, or a sentence of ours.
    var isOurs = false
    let color: Color
    /// The width of the label column before it grows.
    let column: CGFloat
    let isOpen: Bool
    let spoken: String
    let isFocused: Bool
    var isCommand = false
    let showAll: () -> Void

    private static let commandLines = 3

    /// A fingerprint or a hash is too wide to stand beside its label.
    private var above: Bool { size.isAccessibilitySize || (mono && value.whole.count > 32) }

    var body: some View {
        let layout = above ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Theme.Size.labelGap))
        VStack(alignment: .leading, spacing: 4) {
            layout {
                Text(verbatim: label).textRole(.note)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: above ? nil : column * scale, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    if isCommand {
                        FoldedText([value.whole], limit: Self.commandLines, role: .note, mono: true, color: color, isOpen: isOpen, isFocused: isFocused, showAll: showAll)
                    } else {
                        drawnValue
                    }
                    if let second { NameText(second).textRole(.note) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .modifier(CopyMenu(text: value.whole))
            .speaks(spoken)
            if value.isCut, !isOpen, !isCommand {
                CardLink(text: CardText.moreCharacters(value.more), isFocused: isFocused, action: showAll)
                    .padding(.leading, above ? 0 : column * scale + Theme.Size.labelGap)
            }
        }
    }

    @ViewBuilder private var drawnValue: some View {
        if mono, !value.whole.contains(" "), value.whole.count > 32 {
            MachineText(value.whole).foregroundStyle(color)
        } else if mono {
            LongText(isOpen ? value.whole : value.shown).textRole(.note, mono: true, color: color)
        } else if isOurs {
            NameText(value.shown).textRole(.value, color: color)
        } else {
            LongText(isOpen ? value.whole : value.shown).textRole(.value, color: color)
        }
    }
}

/// A fingerprint or a hash, in lines of a fixed length. Left alone, the text system breaks it with a
/// hyphen that is not in it.
public struct MachineText: View {
    let value: String
    public init(_ value: String) { self.value = value }

    public var body: some View {
        // In large text a line has no room, so it may break after each character.
        ViewThatFits(in: .horizontal) {
            Text(verbatim: Self.lines(value))
            Text(verbatim: value.map(String.init).joined(separator: "\u{200B}"))
        }
        .font(TextRole.note.font(mono: true))
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityLabel(Text(verbatim: value))
    }

    /// Two equal lines for a git hash, else lines of 32 characters.
    static func lines(_ value: String) -> String {
        ShownText.lines(value, of: GitObject.isHash(value) ? value.count / 2 : 32)
    }
}

/// One fact that this device checked. There is no way to give it a `Claim`.
public struct FactRow: View {
    private let row: CheckedRow
    private let isOpen: Bool
    private let isFocused: Bool
    private let showAll: () -> Void

    public init(_ row: CheckedRow, isOpen: Bool = false, isFocused: Bool = false, showAll: @escaping () -> Void = {}) {
        self.row = row
        self.isOpen = isOpen
        self.isFocused = isFocused
        self.showAll = showAll
    }

    /// The rows whose value holds a name that the owner or this device gave.
    private static let ours: Set<String> = ["From", "Host", "Where", "New logins"]

    public var body: some View {
        RowBody(label: row.label, value: row.value, second: row.second, mono: row.mono, isOurs: Self.ours.contains(row.label),
                color: Theme.Ink.primary, column: Theme.Size.labelColumn, isOpen: isOpen, spoken: row.spoken, isFocused: isFocused, showAll: showAll)
            .padding(Theme.rowPadding)
    }
}

/// Checked rows on one surface. `link`: a last row that opens something.
public struct FactGroup: View {
    private let rows: [CheckedRow]
    private let isOpen: (CheckedRow) -> Bool
    private let focused: CardControl?
    private let showAll: (CheckedRow) -> Void
    private let link: String?
    private let openLink: () -> Void
    /// The rows share the height that there is.
    var fillsHeight = false

    public init(_ rows: [CheckedRow], link: String? = nil, focused: CardControl? = nil, isOpen: @escaping (CheckedRow) -> Bool = { _ in false },
                showAll: @escaping (CheckedRow) -> Void = { _ in }, openLink: @escaping () -> Void = {}) {
        self.rows = rows
        self.link = link
        self.focused = focused
        self.isOpen = isOpen
        self.showAll = showAll
        self.openLink = openLink
    }

    func filling() -> Self {
        var g = self
        g.fillsHeight = true
        return g
    }

    public var body: some View {
        CheckedSurface {
            ForEach(rows.indices, id: \.self) { i in
                if i > 0 { Hairline(inset: Theme.rowPadding.leading) }
                let row = rows[i]
                FactRow(row, isOpen: isOpen(row), isFocused: focused == .fold(.checked(row.label))) { showAll(row) }
                    .frame(maxHeight: fillsHeight ? .infinity : nil)
            }
            if let link {
                if !rows.isEmpty { Hairline(inset: Theme.rowPadding.leading) }
                CardLink(text: link, identifier: "card.trust", isFocused: focused == .trust, action: openLink)
                    .padding(Theme.rowPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// What a program on the relay can change: beside a rule, gray, and never on a surface. Every place
/// that shows a claim uses this group, with its title.
public struct ClaimGroup: View {
    @ScaledMetric(relativeTo: .footnote) private var scale: CGFloat = 1
    private let rows: [ClaimRow]
    private let focused: CardControl?
    private let isOpen: (ClaimRow) -> Bool
    private let showAll: (ClaimRow) -> Void

    public init(_ rows: [ClaimRow], focused: CardControl? = nil, isOpen: @escaping (ClaimRow) -> Bool = { _ in false },
                showAll: @escaping (ClaimRow) -> Void = { _ in }) {
        self.rows = rows
        self.focused = focused
        self.isOpen = isOpen
        self.showAll = showAll
    }

    public var body: some View {
        // The values start on the line of the checked values above.
        let start = Theme.Size.claimRule + Theme.Size.claimGap
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            GroupHeader(CardText.claimsTitle)
            ForEach(rows.indices, id: \.self) { i in
                let row = rows[i]
                // The steps are there only with details on, and with them every name is whole.
                let open = isOpen(row) || rows.contains { $0.label == Origin.steps }
                if let origin = row.steps {
                    StepList(origin.programs)
                } else {
                    RowBody(label: row.label, value: row.cut, second: row.second?.text, mono: row.mono, color: Theme.Ink.secondary,
                            column: Theme.rowPadding.leading + Theme.Size.labelColumn - start / scale,
                            isOpen: open, spoken: Self.spoken(row, isOpen: open),
                            isFocused: focused == .fold(.claim(row.label)), isCommand: row.isCommand) { showAll(row) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, start)
        .overlay(alignment: .leading) { Theme.claimRule.frame(width: Theme.Size.claimRule).accessibilityHidden(true) }
        // New rows do not show under the group while it still grows. A focus ring has its room.
        .clipShape(Rectangle().inset(by: -Theme.Space.xs))
    }

    static func spoken(_ row: ClaimRow, isOpen: Bool) -> String {
        // A command is read whole: only its picture is folded.
        [CardText.spokenClaim + " " + row.label, isOpen || row.isCommand ? row.value.text : row.cut.shown, row.second?.text].compactMap { $0 }.joined(separator: ", ")
    }
}

/// The rows of `ClaimGroup` where nothing else has details: the steps and the whole command line stay
/// behind the same link as on the card.
public struct ReportedDetails: View {
    private let rows: [ClaimRow]
    @State private var showsDetails = false
    @State private var open: Set<String> = []

    public init(_ rows: [ClaimRow]) { self.rows = rows }

    public var body: some View {
        let shown = rows.filter { showsDetails || !$0.detail }
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            if !shown.isEmpty { ClaimGroup(shown, isOpen: { showsDetails || open.contains($0.label) }, showAll: { open.insert($0.label) }) }
            if rows.contains(where: \.detail) {
                CardLink(text: showsDetails ? CardText.hideDetails : CardText.showDetails, chevron: showsDetails) { showsDetails.toggle() }
            }
        }
    }
}

/// The message of a commit or a tag, on its own surface and always with its label, so it cannot
/// pass as a row of ours. It is folded after 6 drawn lines.
public struct MessageBlock: View {
    private let lines: [String]
    private let isOpen: Bool
    private let isFocused: Bool
    private let showAll: () -> Void

    public init(_ lines: [String], isOpen: Bool = false, isFocused: Bool = false, showAll: @escaping () -> Void = {}) {
        self.lines = lines
        self.isOpen = isOpen
        self.isFocused = isFocused
        self.showAll = showAll
    }

    public var body: some View {
        CheckedSurface {
            VStack(alignment: .leading, spacing: 2) {
                Text("Message").textRole(.note)
                FoldedText(lines, limit: CardModel.foldedLines, role: .value, isOpen: isOpen, isFocused: isFocused, showAll: showAll)
            }
            .modifier(CopyMenu(text: lines.joined(separator: "\n")))
            .padding(Theme.rowPadding)
        }
    }
}

/// A text that folds after some drawn lines, with a link that says how many more there are.
struct FoldedText: View {
    /// More than a screen can draw in 6 lines.
    private static let headCharacters = 3000
    @Environment(\.dynamicTypeSize) private var size
    private let lines: [String]
    private let limit: Int
    private let role: TextRole
    private let mono: Bool
    private let color: Color?
    private let isOpen: Bool
    private let isFocused: Bool
    private let showAll: () -> Void
    @State private var wholeHeight: CGFloat = 0
    @State private var oneLine: CGFloat = 0
    @State private var twoLines: CGFloat = 0

    init(_ lines: [String], limit: Int, role: TextRole, mono: Bool = false, color: Color? = nil, isOpen: Bool, isFocused: Bool, showAll: @escaping () -> Void) {
        self.lines = lines
        self.limit = limit
        self.role = role
        self.mono = mono
        self.color = color
        self.isOpen = isOpen
        self.isFocused = isFocused
        self.showAll = showAll
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if isOpen { LongText(lines: lines).textRole(role, mono: mono, color: color) } else { folded }
            if !isOpen, hidden > 0 {
                CardLink(text: CardText.moreLines(hidden), isFocused: isFocused, action: showAll).padding(.top, 2)
            }
        }
    }

    private var firstLines: String { lines.prefix(limit).joined(separator: "\n") }
    private var head: String { String(firstLines.prefix(Self.headCharacters)) }

    private var drawnHead: String { LongText.breakable(head, over: size.isAccessibilitySize ? 12 : 24, signed: size >= .xLarge ? 12 : 24) }

    private var folded: some View {
        Text(verbatim: drawnHead)
            .textRole(role, mono: mono, color: color)
            .accessibilityLabel(Text(verbatim: head))
            .lineLimit(limit)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .top) {
                // Lines that wrap count too, so this measures the drawn text.
                ZStack(alignment: .top) {
                    Text(verbatim: drawnHead).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { wholeHeight = $0 }
                    Text(verbatim: "X").onGeometryChange(for: CGFloat.self) { $0.size.height } action: { oneLine = $0 }
                    Text(verbatim: "X\nX").onGeometryChange(for: CGFloat.self) { $0.size.height } action: { twoLines = $0 }
                }
                .textRole(role, mono: mono)
                .hidden()
            }
    }

    /// The lines that the fold leaves out, as they would be drawn. In very long lines it is about right.
    private var hidden: Int {
        // Two lines are a little more than twice as high as one.
        let step = twoLines - oneLine
        return Self.hiddenLines(of: lines.count, limit: limit, drawn: step > 0 ? Int(((wholeHeight - oneLine) / step).rounded()) + 1 : 0,
                                measured: head.count, of: firstLines.count)
    }

    static func hiddenLines(of count: Int, limit: Int, drawn: Int, measured: Int, of characters: Int) -> Int {
        let drawnAll = measured < characters ? drawn * characters / max(measured, 1) : drawn
        return max(0, count - limit) + max(0, drawnAll - limit)
    }
}
#endif
