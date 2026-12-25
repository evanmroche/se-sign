#if canImport(SwiftUI)
import SwiftUI

/// The way of a banner from the relay to this iPhone, one line for each station. It is a picture for a
/// sentence: it has no button and no color.
public struct BannerWay: View {
    private struct Station {
        let symbol: Symbols
        let name, does: String
    }

    @ScaledMetric(relativeTo: .body) private var column: CGFloat = Theme.Size.leadColumn
    private let stations: [Station]

    public init(relay: String) {
        stations = [
            Station(symbol: .relay, name: relay, does: "Locks the request, so that only this iPhone can read it"),
            Station(symbol: .notifications, name: "Apple", does: "Delivers it. Cannot read it"),
            Station(symbol: .iPhone, name: "This iPhone", does: "Unlocks it and checks it"),
        ]
    }

    public var body: some View {
        CheckedSurface {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(stations.indices, id: \.self) { row(stations[$0], isLast: $0 == stations.count - 1) }
            }
            .padding(Theme.Space.l)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "The way of a banner"))
    }

    private func row(_ s: Station, isLast: Bool) -> some View {
        HStack(alignment: .top, spacing: Theme.Size.leadGap) {
            VStack(spacing: Theme.Space.xs) {
                Image(s.symbol).textRole(.row, color: Theme.Ink.secondary).frame(width: column)
                if !isLast { Theme.hairline.frame(width: 2).frame(maxHeight: .infinity) }
            }
            VStack(alignment: .leading, spacing: 1) {
                NameText(s.name).textRole(.row)
                NameText(s.does).textRole(.note)
            }
            .padding(.bottom, isLast ? 0 : Theme.Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.bottom, isLast ? 0 : Theme.Space.xs)
        .accessibilityElement(children: .combine)
    }
}
#endif
