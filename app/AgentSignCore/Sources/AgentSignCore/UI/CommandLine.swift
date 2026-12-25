#if canImport(SwiftUI)
import SwiftUI

/// A command that the owner types on another machine, on a line of its own. The copied text is
/// one line, whatever the breaks here.
public struct CommandRow: View {
    @Environment(\.dynamicTypeSize) private var size
    private let command: String
    private let name: String
    private let isInRow: Bool

    /// `name`: what VoiceOver says after "Copy". `isInRow`: it stands in a list row, which has the
    /// color of a surface already.
    public init(_ command: String, name: String = "the command", isInRow: Bool = false) {
        (self.command, self.name, self.isInRow) = (command, name, isInRow)
    }

    public var body: some View {
        // In large text the command needs the whole width.
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 0)) : AnyLayout(HStackLayout(spacing: Theme.Space.s))
        layout {
            Text(verbatim: Self.drawn(command, longest: size.isAccessibilitySize ? 12 : Self.longest))
                .accessibilityLabel(Text(verbatim: command))
                .textRole(.value, mono: true)
                .accessibilityTextContentType(.sourceCode)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Theme.Space.s)
            CopyButton(command, name: name)
        }
        .padding(.leading, Theme.Space.m)
        .background(isInRow ? Theme.surfaceInRow : Theme.cardSurface, in: RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
        .modifier(ContrastBorder(radius: Theme.Radius.block))
    }

    /// The Mac has room for a whole commit ID on one line, so the line breaks before it.
    #if os(macOS)
    private static let longest = 40
    #else
    private static let longest = 28
    #endif

    /// A line breaks only at a space, because a break inside of "agent-sign" could be typed as a space. A
    /// word that is too long for a line breaks after a sign. Each hyphen stays a real one, and only marks
    /// that nobody sees come in between.
    static func drawn(_ command: String, longest: Int) -> String {
        command.split(separator: " ", omittingEmptySubsequences: false).map { word in
            guard word.count <= longest else { return LongText.breakable(String(word), over: longest) }
            return word.map(String.init).joined(separator: "\u{2060}")
        }.joined(separator: " ")
    }
}
#endif
