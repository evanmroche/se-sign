#if canImport(SwiftUI)
import SwiftUI

/// How it goes, or how it ended: a symbol, one bold line, and at most one gray sentence.
public struct ResultLine: View {
    @ScaledMetric(relativeTo: .headline) private var scale: CGFloat = 1
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.lessMotion) private var lessMotion
    private let result: CardModel.Result
    private let link: String?
    private let isFocused: Bool
    private let openLink: () -> Void
    private var inSheet = false

    public init(_ result: CardModel.Result, link: String? = nil, isFocused: Bool = false, openLink: @escaping () -> Void = {}) {
        self.result = result
        self.link = link
        self.isFocused = isFocused
        self.openLink = openLink
    }

    /// The end of a sheet on the Mac. It has the check of the lists: only the card writes the mark.
    public init(sheet words: Words, symbol: Symbols? = nil) {
        self.init(.init(symbol: symbol ?? CardText.symbol(words.tone), words: words))
        inSheet = true
    }

    public var body: some View {
        let words = result.words
        // In large text the words need the whole width.
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.xs))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Theme.Space.s))
        layout {
            symbol
                .foregroundStyle(color)
                // One width, so that the words of each end start on one line.
                .frame(width: inSheet || size.isAccessibilitySize ? nil : Theme.Size.resultColumn * scale)
                // The middle of the symbol is at the middle of the capitals.
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 6 * scale }
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                VStack(alignment: .leading, spacing: 2) {
                    NameText(words.fact).textRole(.resultTitle)
                    // "34 s left" stays on one line.
                    if let s = words.sentence {
                        NameText(s.replacingOccurrences(of: " s left", with: "\u{A0}s\u{A0}left")).textRole(inSheet ? .resultTextInSheet : .resultText).monospacedDigit()
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .speaks([words.fact, words.sentence].compactMap { $0 }.joined(separator: ". ").replacingOccurrences(of: " s left", with: " seconds left"))
                .accessibilityIdentifier("card.result")
                if let command = words.command { CommandRow(command).padding(.top, Theme.Space.xs) }
                if let link {
                    CardLink(text: link, identifier: "card.unexpected", isFocused: isFocused, action: openLink).padding(.top, Theme.Size.linkGap - 2)
                }
            }
        }
    }

    private var color: Color {
        switch result.words.tone {
        case .ok: return Theme.Dot.ok
        case .notice: return Theme.Dot.warning
        case .danger: return Theme.Dot.danger
        case .gray, .plain, .busy: return Theme.Dot.idle
        }
    }

    @ViewBuilder private var symbol: some View {
        let side = (inSheet ? Theme.Size.sheetSymbol : Theme.Size.resultSymbol) * scale
        if let name = result.symbol {
            Icon(name, .fit(side)).modifier(Pulse(isOn: name == .touchKey && !lessMotion))
                .frame(width: side, height: side)
        } else if result.words.tone == .ok {
            AgentSignMoment(height: Theme.Size.approvedMark * scale)
        } else {
            LateSpinner().frame(width: side, height: side)
        }
    }
}

/// Gets lighter and darker while the YubiKey waits for a touch.
private struct Pulse: ViewModifier {
    @State private var isLight = false
    let isOn: Bool

    func body(content: Content) -> some View {
        content.opacity(isOn && isLight ? Theme.Opacity.notReady : 1)
            .animation(isOn ? .easeInOut(duration: 0.8).repeatForever() : nil, value: isLight)
            .onAppear { isLight = isOn }
    }
}

/// A spinner that comes after 0.3 s, so a quick answer shows none.
private struct LateSpinner: View {
    @State private var shows = false

    var body: some View {
        ZStack {
            if shows { ProgressView().controlSize(.small) }
        }
        .task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            shows = true
        }
    }
}
#endif
