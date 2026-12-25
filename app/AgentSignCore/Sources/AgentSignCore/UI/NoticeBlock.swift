#if canImport(SwiftUI)
import SwiftUI

extension RiskLevel {
    var ink: Color { self >= .high ? Theme.Ink.danger : Theme.Ink.warning }
    var symbol: Symbols { self >= .high ? .danger : .notice }
}

/// What the owner must read before the answer: one tinted block, the worst item first. Each danger
/// has its own switch, at the end of its own text. The block never folds and never cuts a text.
public struct NoticeBlock: View {
    @Environment(\.dynamicTypeSize) private var size
    private let items: [CardModel.NoticeItem]
    /// The number of the first switch, for its identifier.
    private let firstSwitch: Int
    private let focused: CardControl?
    private let set: (Danger, Bool) -> Void

    /// It takes the height that there is.
    var fillsHeight = false

    func filling() -> Self {
        var n = self
        n.fillsHeight = true
        return n
    }

    public init(_ items: [CardModel.NoticeItem], firstSwitch: Int = 1, focused: CardControl? = nil, set: @escaping (Danger, Bool) -> Void) {
        self.items = items
        self.firstSwitch = firstSwitch
        self.focused = focused
        self.set = set
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(items.indices, id: \.self) { i in
                if i > 0, items[i - 1].toggle != nil {
                    Hairline().padding(.bottom, Theme.Space.s)
                }
                text(items[i]).padding(.bottom, items[i].toggle != nil || i < items.count - 1 ? Theme.Space.s : 0)
                if let t = items[i].toggle {
                    Hairline()
                    toggle(t, number: firstSwitch + items[..<i].filter { $0.toggle != nil }.count)
                }
            }
        }
        .padding(.horizontal, Theme.Space.m)
        .padding(.top, Theme.Space.s)
        .padding(.bottom, items.last?.toggle == nil ? Theme.Space.s : 0)
        .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
        .background(items.contains { $0.level >= .high } ? Theme.Tint.danger : Theme.Tint.warning,
                    in: RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
    }

    private func text(_ n: CardModel.NoticeItem) -> some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.xs))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Theme.Space.s))
        return layout {
            Icon(n.level.symbol, .notice, color: n.level.ink)
            VStack(alignment: .leading, spacing: 2) {
                NameText(n.fact).textRole(.noticeTitle, color: n.level.ink)
                if let s = n.sentence {
                    if n.mono {
                        Text(verbatim: s).textRole(.note, mono: true, color: Theme.Ink.primary).fixedSize(horizontal: false, vertical: true)
                    } else {
                        NameText(s).textRole(.value)
                    }
                }
                if let advice = n.advice { NameText(advice).textRole(.value) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .speaks(n.spoken)
    }

    private func toggle(_ t: CardModel.Switch, number: Int) -> some View {
        Toggle(isOn: Binding { t.isOn } set: { set(t.danger, $0) }) {
            Text(verbatim: t.text).textRole(.value).fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(CardSwitch())
        .disabled(!t.isEnabled)
        .modifier(FocusRing(isOn: focused == .toggle(t.danger), radius: Theme.Space.xs))
        .accessibilityIdentifier("card.switch.\(number)")
        .padding(.vertical, Theme.Space.xs)
    }
}

/// The one line under the header that names the notices when they do not fit.
struct PinnedLine: View {
    let text: String
    let level: RiskLevel

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Icon(level.symbol, .text)
            Text(verbatim: Theme.drawnName(text)).fixedSize(horizontal: false, vertical: true)
        }
        .textRole(.noticeTitle, color: level.ink)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dynamicTypeSize(Theme.TextLimit.header)
    }
}
#endif
