#if canImport(SwiftUI)
import SwiftUI

/// A command that the owner types on another machine, on a line of its own. The copied text is
/// one line, whatever the breaks here.
public struct CommandRow: View {
    private let command: String
    private let isInRow: Bool

    /// `isInRow`: it stands in a list row, which has the color of a surface already.
    public init(_ command: String, isInRow: Bool = false) {
        self.command = command
        self.isInRow = isInRow
    }

    public var body: some View {
        HStack(spacing: 0) {
            // As it is: a drawn hyphen that is no hyphen would be typed wrong. The sign after it only keeps
            // the word whole, and nobody can copy it from here.
            Text(verbatim: command.replacingOccurrences(of: "-", with: "-\u{2060}"))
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
}
#endif
