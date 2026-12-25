#if os(macOS)
import AgentSignCore
import SwiftUI

// A row that opens in place. Its facts are rows of the same group, with no box around them. So every
// page has one level only.

/// Which row has the keyboard, and how to get to the next one. `DeskPage` sets it.
struct RowFocus {
    let focused: FocusState<String?>.Binding
    let move: (_ from: String, _ step: Int) -> Void
}

private struct RowFocusKey: EnvironmentKey {
    static let defaultValue: RowFocus? = nil
}

extension EnvironmentValues {
    var rowFocus: RowFocus? {
        get { self[RowFocusKey.self] }
        set { self[RowFocusKey.self] = newValue }
    }
}

/// A row that a click, Space or Return works on. The arrow keys go to the next row, and Command-C
/// copies `copies`.
struct ActiveRow<Label: View>: View {
    let id: String
    var copies: String?
    /// What VoiceOver says about an open row. nil: the row opens another page.
    var isOpen: Bool?
    let action: () -> Void
    @ViewBuilder let label: Label
    @Environment(\.rowFocus) private var focus
    /// The ring shows only after a key: after a click everyone knows where they are.
    @State private var showsRing = false

    var body: some View {
        let row = HStack(spacing: Theme.Space.m) {
            label
            Image(.opensPage).font(TextRole.note.font()).imageScale(.small).foregroundStyle(Theme.Dot.idle)
                .rotationEffect(.degrees(isOpen == true ? 90 : 0))
                .frame(width: Theme.Desk.chevron - Theme.Space.m)
                .accessibilityHidden(true)
        }
        .padding(Theme.rowPadding)
        .frame(minHeight: Theme.Size.hitArea)
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityValue(isOpen.map { $0 ? "Open" : "Closed" } ?? "")
        .accessibilityAction(.default, action)
        .id(id)
        if let focus {
            row.focusable(interactions: .edit)
                .focused(focus.focused, equals: id)
                .focusEffectDisabled()
                .overlay {
                    if showsRing {
                        RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                            .strokeBorder(Theme.Ink.link, lineWidth: 2)
                            .padding(2)
                    }
                }
                .onChange(of: focus.focused.wrappedValue == id) { _, now in showsRing = now && NSApp.currentEvent?.type == .keyDown }
                .onKeyPress(keys: [.space, .return], phases: .down) { _ in
                    action()
                    return .handled
                }
                .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                    focus.move(id, key.key == .upArrow ? -1 : 1)
                    return .handled
                }
                .onCopyCommand { copies.map { [NSItemProvider(object: $0 as NSString)] } ?? [] }
        } else {
            row
        }
    }
}

/// A row of a list with its facts under it. It is open while `DeskNavigation.open` has its ID.
struct OpenRow<Label: View, Facts: View>: View {
    @EnvironmentObject private var navigation: DeskNavigation
    @Environment(\.lessMotion) private var lessMotion
    private let id: String
    private let copies: String?
    private let label: (Bool) -> Label
    private let facts: Facts

    /// `copies`: the public key, the address or the fingerprint, for Command-C. `label`: gets if the
    /// row is open. `facts`: `OpenFact`, `OpenClaims` and `OpenButtons`.
    init(_ id: String, copies: String? = nil, @ViewBuilder label: @escaping (Bool) -> Label, @ViewBuilder facts: () -> Facts) {
        self.id = id
        self.copies = copies
        self.label = label
        self.facts = facts()
    }

    var body: some View {
        let isOpen = navigation.open.contains(id)
        VStack(alignment: .leading, spacing: 0) {
            ActiveRow(id: id, copies: copies, isOpen: isOpen, action: toggle) { label(isOpen) }
            if isOpen {
                VStack(alignment: .leading, spacing: 0) { facts }
                    .padding(.leading, Theme.Desk.textEdge)
                    .transition(.opacity)
            }
        }
    }

    private func toggle() {
        withAnimation(lessMotion ? nil : .snappy(duration: 0.2)) { navigation.toggle(id) }
    }
}

/// One fact of an open row that this Mac knows or checked. Reported details go into `OpenClaims`.
struct OpenFact: View {
    private let label: String
    private let value: String
    private let second: String?
    private let mono: Bool
    private let copies: Bool

    /// `copies`: with a button that copies the value.
    init(_ label: String, _ value: String, second: String? = nil, mono: Bool = false, copies: Bool = false) {
        self.label = label
        self.value = value
        self.second = second
        self.mono = mono
        self.copies = copies
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // It ends where the text and the copy symbols end, as the line between two rows.
            Hairline().padding(.trailing, Theme.rowPadding.trailing)
            HStack(alignment: .firstTextBaseline, spacing: Theme.Size.labelGap) {
                Text(verbatim: label).textRole(.row, color: Theme.Ink.secondary).frame(width: Theme.Desk.factLabel, alignment: .leading)
                VStack(alignment: .leading, spacing: 1) {
                    if mono { MachineText(value) } else { NameText(value).textRole(.row) }
                    if let second { NameText(second).textRole(.note) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .contextMenu { Button("Copy") { DeskPasteboard.copy(value) } }
                // Its hit area is higher than a line of text, and must not make the row higher.
                if copies { CopyButton(value, name: label).padding(.vertical, -Theme.Space.s) }
            }
            .padding(.vertical, Theme.rowPadding.top)
            .padding(.trailing, Theme.rowPadding.trailing)
        }
    }
}

/// What a program on the relay could change, in an open row. There is no bare page here, so it stands in a cut-out.
struct OpenClaims: View {
    let relay: String
    let rows: [ClaimRow]
    @State private var open: Set<String> = []

    var body: some View {
        if !rows.isEmpty {
            ClaimGroup(rows, relay: relay, isOpen: { open.contains($0.label) }, showAll: { open.insert($0.label) })
                .padding(.vertical, Theme.Space.s)
                .padding(.horizontal, Theme.Space.m)
                .background(Theme.cardPage, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .padding(.trailing, Theme.rowPadding.trailing)
                .padding(.bottom, Theme.Space.m)
        }
    }
}

/// The last line of an open row: what the owner can do at the left, and what removes something at
/// the right.
struct OpenButtons<Actions: View, Destructive: View>: View {
    @ViewBuilder let actions: Actions
    @ViewBuilder let destructive: Destructive

    var body: some View {
        VStack(spacing: 0) {
            Hairline().padding(.trailing, Theme.rowPadding.trailing)
            HStack(spacing: Theme.Space.s) {
                actions
                Spacer(minLength: Theme.Space.s)
                destructive
            }
            .padding(.vertical, Theme.Space.s)
            .padding(.trailing, Theme.rowPadding.trailing)
        }
    }
}

/// Asks before it removes something. Only its text is red: a red button would be the loudest thing here.
struct DangerButton: View {
    @Environment(\.isEnabled) private var isEnabled
    private let title: String
    private let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) { Text(verbatim: title).foregroundStyle(isEnabled ? Theme.Ink.danger : Theme.Ink.secondary) }
    }
}

/// A button of a row, at its right edge. In a row that opens, the button is a control of its own, so it
/// stands over the row, and `RowButton.Room` keeps its place in the label.
struct RowButton: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { Text(verbatim: title) }.fixedSize()
    }

    struct Room: View {
        let title: String
        var body: some View { RowButton(title: title) {}.hidden() }
    }
}

extension View {
    /// `title`: nil for a row with no button.
    func rowButton(_ title: String?, isOff: Bool = false, action: @escaping () -> Void) -> some View {
        overlay(alignment: .topTrailing) {
            if let title {
                RowButton(title: title, action: action)
                    .disabled(isOff)
                    .padding(.trailing, Theme.rowPadding.trailing + Theme.Desk.chevron)
                    .padding(.top, Theme.rowPadding.top + Theme.Space.xs)
            }
        }
    }
}
#endif
