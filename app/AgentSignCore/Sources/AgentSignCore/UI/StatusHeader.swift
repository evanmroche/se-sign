#if canImport(SwiftUI)
import SwiftUI

/// The first thing on the main page of each app: is it working, and if not, what is the one next
/// step. The page puts it on a row surface.
public struct StatusHeader: View {
    public struct Step {
        let title: String
        let isMain: Bool
        let run: () -> Void

        /// `isMain`: a filled button, for a step that cannot wait.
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
        HStack(alignment: .top, spacing: Theme.Space.m) {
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
                    // In large text two links have no room beside each other.
                    let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.l))
                        : AnyLayout(HStackLayout(spacing: Theme.Space.xl))
                    layout {
                        ForEach(steps.indices, id: \.self) { i in
                            if steps[i].isMain {
                                Button(action: steps[i].run) { Text(verbatim: steps[i].title) }.buttonStyle(.borderedProminent).tint(Theme.Fill.accent)
                                    .accessibilityIdentifier("status.step.\(i + 1)")
                            } else {
                                CardLink(text: steps[i].title, identifier: "status.step.\(i + 1)", action: steps[i].run)
                            }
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
#endif
