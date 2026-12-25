#if canImport(SwiftUI)
import SwiftUI

/// A command that the owner types on another machine, on a line of its own. The copied text is
/// one line, whatever the breaks here.
public struct CommandRow: View {
    @Environment(\.dynamicTypeSize) private var size
    private let command: String
    private let isInRow: Bool

    /// `isInRow`: it stands in a list row, which has the color of a surface already.
    public init(_ command: String, isInRow: Bool = false) {
        self.command = command
        self.isInRow = isInRow
    }

    public var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: Self.drawn(command, longest: size.isAccessibilitySize ? 12 : 28))
                .accessibilityLabel(Text(verbatim: command))
                .textRole(.value, mono: true)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Theme.Space.s)
            CopyButton(command, name: "the command")
        }
        .padding(.leading, Theme.Space.m)
        .background(isInRow ? Theme.surfaceInRow : Theme.cardSurface, in: RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
        .modifier(ContrastBorder(radius: Theme.Radius.block))
    }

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
