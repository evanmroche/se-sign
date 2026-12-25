#if canImport(SwiftUI)
import SwiftUI

/// The times of an SSH access. All of them show at once, in one row, or in one column in large text.
public struct TimePicker: View {
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.increasedContrast) private var more
    private let times: [CardModel.Time]
    private let focused: CardControl?
    private let pick: (Int) -> Void

    public init(_ times: [CardModel.Time], focused: CardControl? = nil, pick: @escaping (Int) -> Void) {
        self.times = times
        self.focused = focused
        self.pick = pick
    }

    public var body: some View {
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: Theme.Size.timeButtonGap)) : AnyLayout(SharedRow(gap: Theme.Size.timeButtonGap))
        layout {
            ForEach(times, id: \.seconds) { t in
                Button { pick(t.seconds) } label: { label(t) }
                    .buttonStyle(PressStyle())
                    .disabled(!t.isEnabled)
                    .opacity(t.isEnabled ? 1 : Theme.Opacity.notReady)
                    .modifier(FocusRing(isOn: focused == .time(t.seconds), radius: Theme.Radius.control))
                    .accessibilityLabel(Text(verbatim: t.spoken))
                    .accessibilityAddTraits(t.isPicked ? .isSelected : [])
                    .accessibilityIdentifier("card.time.\(t.seconds)")
            }
        }
    }

    private func label(_ t: CardModel.Time) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        return Text(verbatim: t.text)
            .textRole(.value, color: t.isPicked ? Theme.Ink.link : Theme.Ink.primary)
            .fontWeight(t.isPicked ? .bold : .medium)
            .padding(.vertical, Theme.Space.s)
            .frame(maxWidth: .infinity, minHeight: Theme.Size.timeButton)
            .background(t.isPicked ? Theme.Tint.accent : Theme.cardSurface, in: shape)
            // Border and weight show the choice, also with no color.
            .overlay(shape.strokeBorder(t.isPicked ? Theme.Ink.link : more ? Theme.controlBorder : Theme.hairline, lineWidth: t.isPicked ? 2 : 1))
    }
}

/// A row of views with the same width. The width does not depend on what is in them, so nothing
/// moves when one of them turns bold.
struct SharedRow: Layout {
    let gap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Wide enough for the widest text in each place.
        let widest = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let ideal = widest * CGFloat(subviews.count) + gaps(subviews)
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: ideal, height: 0)).width
        let one = share(width, subviews)
        return CGSize(width: width, height: subviews.map { $0.sizeThatFits(.init(width: one, height: nil)).height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let one = share(bounds.width, subviews)
        for (i, view) in subviews.enumerated() {
            view.place(at: CGPoint(x: bounds.minX + CGFloat(i) * (one + gap), y: bounds.minY), proposal: .init(width: one, height: bounds.height))
        }
    }

    private func gaps(_ subviews: Subviews) -> CGFloat { gap * CGFloat(max(0, subviews.count - 1)) }
    private func share(_ width: CGFloat, _ subviews: Subviews) -> CGFloat { max(0, width - gaps(subviews)) / CGFloat(max(1, subviews.count)) }
}

/// What the picked time means: the facts, or for a long time the notice with its switch. All forms are there, and
/// one shows. Each has the height of the tallest one, and fills it, so a new time moves nothing and leaves no hole.
public struct GrantBlock: View {
    private let grants: [CardModel.Grant]
    private let title: String
    private let line: String?
    private let focused: CardControl?
    private let set: (Danger, Bool) -> Void

    /// `line`: true for every time, so it has one place under all forms.
    public init(_ grants: [CardModel.Grant], title: String, line: String?, focused: CardControl? = nil, set: @escaping (Danger, Bool) -> Void) {
        self.grants = grants
        self.title = title
        self.line = line
        self.focused = focused
        self.set = set
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            SameHeight {
                ForEach(grants, id: \.seconds) { g in
                    if g.isShown { form(g) } else { form(g).hidden() }
                }
            }
            if let line { NameText(line).textRole(.note) }
        }
    }

    @ViewBuilder private func form(_ g: CardModel.Grant) -> some View {
        if let n = g.notice {
            NoticeBlock([n], focused: focused, set: set).filling()
        } else {
            VStack(alignment: .leading, spacing: Theme.Size.groupHeaderGap) {
                GroupHeader(title)
                FactGroup(g.rows).filling()
            }
        }
    }
}

/// Views on top of each other, each with the height that the tallest one wants.
private struct SameHeight: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.init(width: proposal.width, height: nil)) }
        return CGSize(width: proposal.width ?? sizes.map(\.width).max() ?? 0, height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews { view.place(at: bounds.origin, proposal: .init(bounds.size)) }
    }
}
#endif
