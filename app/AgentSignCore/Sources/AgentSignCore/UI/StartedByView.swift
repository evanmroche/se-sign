#if canImport(SwiftUI)
import SwiftUI

/// Which program asked: its name, and what it did in plain words. Only `ClaimGroup` draws it, because
/// a program can change its name.
struct StartedByView: View {
    @Environment(\.dynamicTypeSize) private var size
    private let origin: Origin
    private let whole: Bool

    /// `whole`: a long name is not cut.
    init(_ origin: Origin, whole: Bool = false) {
        self.origin = origin
        self.whole = whole
    }

    private var symbol: Symbols {
        switch origin.main {
        case .program(_, agent: .some): return .agent
        case .program, .person: return .program
        case .notKnown: return .unknown
        }
    }

    var body: some View {
        // Gray as every claim: in black it would look like something that this device checked.
        let gray = Theme.Ink.secondary
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.xs))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Theme.Space.s))
        layout {
            Icon(symbol, .cardRow, color: gray)
            VStack(alignment: .leading, spacing: 2) {
                LongText(origin.name(whole: whole)).textRole(.value, color: gray).fontWeight(.medium)
                NameText(origin.did).textRole(.note)
            }
        }
    }
}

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
