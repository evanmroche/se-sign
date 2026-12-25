#if canImport(SwiftUI)
import SwiftUI

/// The band at the top of every screen and every card of the demo. It is in the picture of the card, so a cut
/// picture still says it. Words and stripes say the same, and with Increase Contrast it is plain.
public struct DemoBand: View {
    /// At least this high, and the stripes are this wide.
    private static let height: CGFloat = 32, stripe: CGFloat = 9
    private static let plateRadius: CGFloat = 5

    private let text: String?

    /// `text`: after the word DEMO, on a screen.
    public init(_ text: String? = nil) { self.text = text }

    public var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) { words }
            VStack(spacing: 0) { words }.multilineTextAlignment(.center)
        }
        .dynamicTypeSize(Theme.TextLimit.header)
        .padding(.horizontal, Theme.Space.m)
        .padding(.vertical, Theme.Space.xs / 2)
        .background(Theme.Demo.plate, in: RoundedRectangle(cornerRadius: Self.plateRadius, style: .continuous))
        .padding(.vertical, Theme.Space.xs)
        .padding(.horizontal, Theme.Space.l)
        .frame(maxWidth: .infinity, minHeight: Self.height)
        .background { stripes }
        .overlay(alignment: .top) { edge }
        .overlay(alignment: .bottom) { edge }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: ["Demo", text].compactMap { $0 }.joined(separator: ". ")))
        .accessibilityIdentifier("demo.band")
    }

    @ViewBuilder private var words: some View {
        Text(verbatim: "DEMO").textRole(.kind, color: Theme.Demo.text).fontWeight(.bold).tracking(0.5).fixedSize()
        if let text { Text(verbatim: text).textRole(.kind, color: Theme.Demo.text).fontWeight(.regular) }
    }

    private var edge: some View { Theme.claimRule.frame(height: 1) }

    private var stripes: some View {
        Canvas { c, size in
            c.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Theme.Demo.plate))
            var lines = Path()
            // Across the slope each stripe and each gap is `stripe` wide.
            for x in stride(from: -size.height, through: size.width + size.height, by: 2 * Self.stripe * 2.0.squareRoot()) {
                lines.move(to: CGPoint(x: x, y: size.height + Self.stripe))
                lines.addLine(to: CGPoint(x: x + size.height + 2 * Self.stripe, y: -Self.stripe))
            }
            c.stroke(lines, with: .color(Theme.Demo.stripe), lineWidth: Self.stripe)
        }
    }
}
#endif
