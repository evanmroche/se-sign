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
                    .layoutValue(key: SharedRow.Share.self, value: t.seconds == SSHCertCheck.oneTime ? Theme.Size.firstTimeShare : 1)
            }
        }
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: times.first(where: \.isPicked)?.seconds)
        #endif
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

/// A row of views that share its width. The share does not depend on what is in them, so nothing
/// moves when one of them turns bold.
struct SharedRow: Layout {
    struct Share: LayoutValueKey { static let defaultValue: CGFloat = 1 }
    let gap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // Wide enough for each text in its own share.
        let one = subviews.map { $0.sizeThatFits(.unspecified).width / $0[Share.self] }.max() ?? 0
        let ideal = one * subviews.map { $0[Share.self] }.reduce(0, +) + gap * CGFloat(max(0, subviews.count - 1))
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: ideal, height: 0)).width
        let height = zip(subviews, widths(width, subviews)).map { $0.sizeThatFits(.init(width: $1, height: nil)).height }.max() ?? 0
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (view, width) in zip(subviews, widths(bounds.width, subviews)) {
            view.place(at: CGPoint(x: x, y: bounds.minY), proposal: .init(width: width, height: bounds.height))
            x += width + gap
        }
    }

    private func widths(_ width: CGFloat, _ subviews: Subviews) -> [CGFloat] {
        let shares = subviews.map { $0[Share.self] }
        let free = max(0, width - gap * CGFloat(max(0, subviews.count - 1)))
        return shares.map { free * $0 / max(shares.reduce(0, +), 1) }
    }
}

/// What the picked time means: the facts, or for a long time the notice with its switch. All forms
/// are there, and one shows, so the block always has the height of the tallest one.
public struct GrantBlock: View {
    private let grants: [CardModel.Grant]
    private let title: String
    private let focused: CardControl?
    private let set: (Danger, Bool) -> Void

    public init(_ grants: [CardModel.Grant], title: String, focused: CardControl? = nil, set: @escaping (Danger, Bool) -> Void) {
        self.grants = grants
        self.title = title
        self.focused = focused
        self.set = set
    }

    public var body: some View {
        ZStack(alignment: .top) {
            ForEach(grants, id: \.seconds) { g in
                if g.isShown { form(g) } else { form(g).hidden() }
            }
        }
    }

    @ViewBuilder private func form(_ g: CardModel.Grant) -> some View {
        VStack(alignment: .leading, spacing: Theme.Size.blockGap) {
            if let n = g.notice { NoticeBlock([n], focused: focused, set: set) }
            if !g.rows.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Size.groupHeaderGap) {
                    GroupHeader(title)
                    FactGroup(g.rows)
                }
            }
        }
    }
}
#endif
