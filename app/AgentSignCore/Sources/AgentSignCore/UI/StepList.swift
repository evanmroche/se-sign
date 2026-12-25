#if canImport(SwiftUI)
import SwiftUI

/// Every program between the first one and the request, from top to bottom. A thin line joins the
/// numbers.
struct StepList: View {
    @ScaledMetric(relativeTo: .footnote) private var column = Theme.Size.leadColumn
    #if os(macOS)
    private let line: CGFloat = 15
    #else
    @ScaledMetric(relativeTo: .footnote) private var line: CGFloat = 18
    #endif
    private let programs: [Claim]

    init(_ programs: [Claim]) { self.programs = programs }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: Origin.steps).textRole(.note).padding(.bottom, Theme.Space.xs)
                .accessibilityLabel(Text(verbatim: "\(CardText.spokenClaim) \(Origin.steps)"))
            ForEach(programs.indices, id: \.self) { i in step(i, programs[i].text) }
        }
        .accessibilityElement(children: .contain)
    }

    private func step(_ i: Int, _ name: String) -> some View {
        let isLast = i == programs.count - 1
        return HStack(alignment: .firstTextBaseline, spacing: Theme.Space.xs) {
            Text(verbatim: "\(i + 1)").textRole(.note).monospacedDigit().frame(width: column)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) { words(name) }
                VStack(alignment: .leading, spacing: 0) { words(name) }
            }
        }
        .padding(.bottom, isLast ? 0 : Theme.Space.s)
        .background(alignment: .leading) {
            if !isLast { Theme.controlBorder.opacity(0.5).frame(width: 1).padding(.top, line).frame(width: column) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: Origin.spokenStep(i, name)))
    }

    @ViewBuilder private func words(_ name: String) -> some View {
        LongText(name).textRole(.note).fontWeight(.medium)
        if let note = Origin.note(name) { Text(verbatim: note).textRole(.note).fixedSize(horizontal: false, vertical: true) }
    }
}
#endif
