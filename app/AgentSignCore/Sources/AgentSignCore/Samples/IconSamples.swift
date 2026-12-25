#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import SwiftUI

/// Every icon beside its name, at the sizes of a row, a card header, and a result. A new icon must look
/// as if the same hand drew it.
final class IconSamples: SampleSet {
    override var samples: [Sample] {
        [Sample("icons.all") { IconSheet() }]
    }
}

private struct IconSheet: View {
    var body: some View {
        let all = Symbols.allCases, half = (all.count + 1) / 2
        HStack(alignment: .top, spacing: Theme.Space.l) {
            column(all.prefix(half))
            column(all.dropFirst(half))
        }
        .padding(Theme.Space.l)
        .background(Theme.surface)
        // The two columns have no room for larger text.
        .dynamicTypeSize(...DynamicTypeSize.large)
    }

    private func column(_ symbols: ArraySlice<Symbols>) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(symbols, id: \.self) { s in
                HStack(spacing: Theme.Space.xs) {
                    Icon(s, .fit(Theme.Size.resultSymbol)).frame(width: 34)
                    Icon(s, .row)
                    Icon(s, .cardHeader)
                    Text(verbatim: "\(s)").textRole(.note).lineLimit(1).fixedSize()
                }
                .frame(height: 30)
            }
        }
        .foregroundStyle(Theme.Ink.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
