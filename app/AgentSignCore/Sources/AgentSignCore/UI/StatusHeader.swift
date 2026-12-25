#if canImport(SwiftUI)
import SwiftUI

/// The first thing on the main page of each app: is it working, and if not, what is the one next
/// step. The page puts it on a row surface.
public struct StatusHeader: View {
    public struct Step {
        let title: String
        let isMain: Bool
        let run: () -> Void

        /// `isMain`: the blue button. Trouble has a quiet one.
        public init(_ title: String, isMain: Bool = false, run: @escaping () -> Void) {
            self.title = title
            self.isMain = isMain
            self.run = run
        }
    }

    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric(relativeTo: .title3) private var markGap: CGFloat = 7
    private let level: StatusMark.Level?
    private let title: String
    private let lines: [String]
    private let text: String?
    private let steps: [Step]

    /// `level`: nil when the words say it, as for a waiting request. `lines`: gray, under the title.
    /// `text`: what is wrong.
    public init(_ level: StatusMark.Level?, _ title: String, lines: [String] = [], text: String? = nil, steps: [Step] = []) {
        self.level = level
        self.title = title
        self.lines = lines
        self.text = text
        self.steps = steps
    }

    #if os(macOS)
    private static let tile: CGFloat = 40
    #else
    private static let tile: CGFloat = 46
    #endif

    public var body: some View {
        // A title alone stands beside the middle of the tile.
        // In large text the words need the whole width.
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.s))
            : AnyLayout(HStackLayout(alignment: lines.isEmpty && text == nil && steps.isEmpty ? .center : .top, spacing: Theme.Space.m))
        layout {
            AgentSignTile(size: Self.tile)
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: markGap) {
                        if let level { StatusMark(level, in: .title) }
                        NameText(title).textRole(.status)
                    }
                    ForEach(lines, id: \.self) { NameText($0).textRole(.note) }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                if let text { NameText(text).textRole(.value).padding(.top, Theme.Space.s) }
                if !steps.isEmpty {
                    // In large text two buttons, and at any size three, have no room beside each other.
                    let layout = size.isAccessibilitySize || steps.count > 2 ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.s))
                        : AnyLayout(HStackLayout(spacing: Theme.Space.s))
                    layout {
                        ForEach(steps.indices, id: \.self) { i in
                            StepButton(step: steps[i]).accessibilityIdentifier("status.step.\(i + 1)")
                        }
                    }
                    .padding(.top, Theme.Space.s)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minHeight: Self.tile)
    }
}

/// The button of a step. The small button of iOS has a hit area that is no higher than its shape, so the
/// iPhone draws its own. On the iPhone a tap beside it must not open the row.
private struct StepButton: View {
    @Environment(\.increasedContrast) private var more
    let step: StatusHeader.Step

    var body: some View {
        #if os(iOS)
        let shape = RoundedRectangle(cornerRadius: Theme.Space.s, style: .continuous)
        Button(action: step.run) {
            Text(verbatim: step.title).textRole(.value, color: step.isMain ? Theme.Fill.onAccent : Theme.Ink.link).fontWeight(.medium)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, Theme.Space.m)
                .padding(.vertical, Theme.Space.xs + 1)
                .background(step.isMain ? Theme.Fill.accent : Theme.Tint.accent, in: shape)
                .overlay { if more { shape.strokeBorder(Theme.controlBorder) } }
                .contentShape(HitArea())
        }
        .buttonStyle(DimStyle())
        #else
        let button = Button(action: step.run) { Text(verbatim: step.title).fontWeight(.medium) }
        if step.isMain { button.buttonStyle(.borderedProminent).tint(Theme.Fill.accent) } else { button }
        #endif
    }
}
#endif
