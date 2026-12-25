#if canImport(SwiftUI)
import SwiftUI

/// A button of the card. Never red and never green: Deny is the safe answer, and Approve is no result.
public struct CardButton: View {
    @Environment(\.lessMotion) private var lessMotion
    @Environment(\.increasedContrast) private var more
    private let button: CardModel.Button
    private let showsSymbol: Bool
    private let isFocused: Bool
    private let identifier: String
    private let action: () -> Void

    /// `identifier`: for a button that is not on the card.
    public init(_ button: CardModel.Button, showsSymbol: Bool = true, isFocused: Bool = false, identifier: String? = nil, action: @escaping () -> Void) {
        self.button = button
        self.identifier = identifier ?? button.identifier
        self.showsSymbol = showsSymbol
        self.isFocused = isFocused
        self.action = action
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        Button(action: action) {
            HStack(spacing: Theme.Space.s) {
                if showsSymbol, let s = button.symbol { Icon(s, .button) }
                Text(verbatim: button.text).multilineTextAlignment(.center)
                    // It gets more lines before it would lose a word.
                    .fixedSize(horizontal: false, vertical: true)
            }
            .textRole(.button, color: ink)
            // The room of the sign is there on both sides from the start, so the text never moves.
            .padding(.horizontal, mayHaveKey ? Theme.Size.keyRoom : Theme.Space.m)
            .padding(.vertical, Theme.Space.s)
            .frame(maxWidth: .infinity, minHeight: Theme.Size.button)
            .background(fill, in: shape)
            .overlay(alignment: .trailing) { signs }
            .overlay {
                if button.look == .outline {
                    shape.strokeBorder(Theme.controlBorder, lineWidth: 1.5)
                } else if more, button.look == .neutral {
                    shape.strokeBorder(Theme.controlBorder)
                }
            }
        }
        .buttonStyle(PressStyle())
        .disabled(!button.isReady)
        .opacity(button.isReady ? 1 : Theme.Opacity.notReady)
        // Off is off at once: with another time, the old text must not shine through the new one.
        .animation(button.isReady && !lessMotion ? .easeOut(duration: 0.15) : nil, value: button.isReady)
        #if os(macOS)
        // The desk card takes the keyboard after a click on no control, so it must hear of this one too.
        // It does nothing for a button that is off.
        .overlay { if !button.isReady { Color.clear.contentShape(Rectangle()).onTapGesture(perform: action).accessibilityHidden(true) } }
        #endif
        .modifier(FocusRing(isOn: isFocused, radius: Theme.Radius.control))
        .accessibilityLabel(Text(verbatim: button.spoken))
        .accessibilityHint(Text(verbatim: CardText.keyHint(button.keys)))
        .accessibilityIdentifier(identifier)
    }

    private var mayHaveKey: Bool {
        #if os(macOS)
        return [.deny, .approve, .unlock].contains(button.action)
        #else
        return false
        #endif
    }

    /// The keys that press this button now: small, and in the color of its text.
    @ViewBuilder private var signs: some View {
        if !button.keys.isEmpty {
            HStack(spacing: Theme.Space.s) {
                ForEach(button.keys, id: \.self) { Text(verbatim: $0 == .esc ? "esc" : "\u{21A9}\u{FE0E}") }
            }
            .textRole(.note, color: ink)
            .padding(.trailing, Theme.Space.s)
            .accessibilityHidden(true)
        }
    }

    private var ink: Color {
        switch button.look {
        case .primary: return Theme.Fill.onAccent
        case .strong: return Theme.Fill.onStrong
        case .neutral, .outline: return Theme.Ink.primary
        }
    }

    private var fill: Color {
        switch button.look {
        case .primary: return Theme.Fill.accent
        case .strong: return Theme.Fill.strong
        case .neutral: return Theme.Fill.neutral
        case .outline: return .clear
        }
    }
}

/// The part of the card that never scrolls: the time or the result, then the buttons. It keeps its
/// height when its content changes, so no button moves. `extra` stands over the buttons.
public struct CardFooter<Extra: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.lessMotion) private var lessMotion
    @Environment(\.cardFillsPanel) private var fills
    private let footer: CardModel.Footer
    private let focused: CardControl?
    /// A gray line under the buttons of the iPhone.
    private let note: String?
    private let hidesNote: Bool
    private let extra: Extra
    private let press: (CardModel.Button.Action) -> Void
    private let openLink: () -> Void
    /// Buttons that stand after those of the model. Only the demo has some.
    private var others: [AnyView] = []

    public init(_ footer: CardModel.Footer, focused: CardControl? = nil, note: String? = nil, hidesNote: Bool = false,
                press: @escaping (CardModel.Button.Action) -> Void, openLink: @escaping () -> Void, @ViewBuilder extra: () -> Extra) {
        self.footer = footer
        self.focused = focused
        self.note = note
        self.hidesNote = hidesNote
        self.press = press
        self.openLink = openLink
        self.extra = extra()
    }

    func with(_ others: [AnyView]) -> Self {
        var f = self
        f.others = others
        return f
    }

    public var body: some View {
        VStack(spacing: 0) {
            Hairline()
            ZStack(alignment: .top) {
                if footer.time == nil { smallest.hidden() }
                content
                    .id(footer.result?.words.fact ?? "")
                    .transition(Self.change)
            }
            .frame(minHeight: Theme.Size.footerMin, alignment: .top)
            if let note { lastLine(note).opacity(hidesNote ? 0 : 1).accessibilityHidden(hidesNote) }
        }
        // The panel of the Mac moves the card itself.
        .animation(lessMotion || fills ? nil : .easeInOut(duration: 0.2), value: footer.result?.words.fact)
    }

    /// 0.2 s together. The old text goes first, because nobody can read two texts in one place.
    private static var change: AnyTransition {
        .asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.14).delay(0.06)), removal: .opacity.animation(.easeOut(duration: 0.1)))
    }

    private func lastLine(_ s: String) -> some View {
        Text(verbatim: s).textRole(.note).multilineTextAlignment(.center)
            // The request needs the room more.
            .dynamicTypeSize(Theme.TextLimit.header)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding(.top, Theme.Space.s)
    }

    /// The room of the time line, and the two buttons.
    private var smallest: some View {
        VStack(spacing: 0) {
            timeLine("0 s left").padding(.top, Theme.Space.m)
            VStack(spacing: Theme.Space.s) {
                CardButton(.init(.deny, "Deny")) {}
                // Large text puts one button under the other.
                if size.isAccessibilitySize { CardButton(.init(.deny, "Deny")) {} }
            }
            .dynamicTypeSize(Theme.TextLimit.button)
            .padding(.top, Theme.Size.buttonGap)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let time = footer.time { timeLine(time).padding(.top, Theme.Space.m) }
            if let r = footer.result {
                // It stops growing with the buttons, or it would push the request off the screen.
                let line = ResultLine(r, link: footer.link, isFocused: focused == .unexpected, openLink: openLink)
                    .dynamicTypeSize(Theme.TextLimit.button)
                if footer.time == nil, !size.isAccessibilitySize {
                    // Every result has its first baseline at one height under the hairline.
                    ZStack(alignment: .topLeading) {
                        Color.clear.frame(width: 0, height: 0)
                        line.alignmentGuide(.top) { $0[.firstTextBaseline] - Theme.Size.resultBaseline }
                    }
                } else {
                    line.padding(.top, Theme.Space.m)
                }
            }
            extra
            if !footer.buttons.isEmpty || !others.isEmpty {
                buttons.padding(.top, footer.result == nil ? Theme.Size.buttonGap : Theme.Space.m)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Time

    private func timeLine(_ time: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                timeText(time)
                Spacer(minLength: 0)
                rightText
            }
            VStack(alignment: .leading, spacing: 2) {
                timeText(time)
                rightText.fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .dynamicTypeSize(Theme.TextLimit.header)
    }

    private func timeText(_ time: String) -> some View {
        HStack(spacing: Theme.Space.xs) {
            // Never red: a hurry is not a danger.
            if footer.isShort { Icon(.timeLeft, .text) }
            Text(verbatim: time).monospacedDigit()
        }
        .textRole(.value, color: footer.isShort ? Theme.Ink.primary : Theme.Ink.secondary)
        .fontWeight(footer.isShort ? .semibold : .regular)
        .speaks(footer.spokenTime ?? time)
        .accessibilityIdentifier("card.timeleft")
    }

    @ViewBuilder private var rightText: some View {
        if let right = footer.right {
            Text(verbatim: Theme.drawnName(right)).textRole(.value, color: Theme.Ink.secondary).accessibilityLabel(Text(verbatim: right))
        }
    }

    // MARK: Buttons

    /// Symbol and text, then text alone, then one button under the other. Never cut, never smaller.
    private var buttons: some View {
        Group {
            if size.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    row(symbols: true)
                    row(symbols: false)
                    stacked
                }
            }
        }
        .dynamicTypeSize(Theme.TextLimit.button)
    }

    private func row(symbols: Bool) -> some View {
        #if os(iOS)
        // Deny has a fixed width beside Approve, so Approve has room for its text.
        let narrow = footer.buttons.last?.action == .approve || (!footer.buttons.isEmpty && !others.isEmpty)
        #else
        let narrow = false
        #endif
        let layout = narrow ? AnyLayout(HStackLayout(spacing: Theme.Size.buttonGap)) : AnyLayout(SharedRow(gap: Theme.Size.buttonGap))
        return layout {
            ForEach(footer.buttons, id: \.identifier) { b in
                one(b, symbol: symbols).modifier(DenyWidth(isOn: narrow && b.action == .deny))
            }
            ForEach(others.indices, id: \.self) { others[$0] }
        }
    }

    private var stacked: some View {
        VStack(spacing: Theme.Space.s) {
            ForEach(footer.buttons, id: \.identifier) { one($0, symbol: false) }
            ForEach(others.indices, id: \.self) { others[$0] }
        }
    }

    private func one(_ b: CardModel.Button, symbol: Bool) -> some View {
        CardButton(b, showsSymbol: symbol, isFocused: focused == .button(b.action)) { press(b.action) }
    }

    private struct DenyWidth: ViewModifier {
        let isOn: Bool
        func body(content: Content) -> some View {
            #if os(iOS)
            if isOn { content.frame(width: Theme.Size.denyWidth) } else { content }
            #else
            content
            #endif
        }
    }
}
#endif
