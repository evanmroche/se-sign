#if canImport(SwiftUI)
import SwiftUI

/// A command that the owner types on another machine, on a line of its own. The copied text is
/// one line, whatever the breaks here.
public struct CommandRow: View {
    /// The width of the text, and of ten letters. Each letter is as wide as the others.
    @State private var width: CGFloat = 0
    @State private var ten: CGFloat = 0
    private let command: String
    private let name: String
    private let isInRow: Bool

    /// `name`: what VoiceOver says after "Copy". `isInRow`: it stands in a list row, which has the
    /// color of a surface already.
    public init(_ command: String, name: String = "the command", isInRow: Bool = false) {
        (self.command, self.name, self.isInRow) = (command, name, isInRow)
    }

    public var body: some View {
        HStack(spacing: 0) {
            Text(verbatim: Self.drawn(command, longest: width > 0 && ten > 0 ? Int(width / ten * 10) : 28))
                .accessibilityLabel(Text(verbatim: command))
                .textRole(.value, mono: true)
                .accessibilityTextContentType(.sourceCode)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                .background {
                    Text(verbatim: "0000000000").textRole(.value, mono: true).fixedSize().hidden().accessibilityHidden(true)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { ten = $0 }
                }
                .padding(.vertical, Theme.Space.s)
            CopyButton(command, name: name)
        }
        .padding(.leading, Theme.Space.m)
        .background(isInRow ? Theme.surfaceInRow : Theme.cardSurface, in: RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
        .modifier(ContrastBorder(radius: Theme.Radius.block))
    }

    /// A line breaks only at a space, because a break inside of "agent-sign" could be typed as a space. A
    /// word that is longer than a line of `longest` letters also breaks after a "/", and when that is not
    /// enough, after a comma. Each hyphen stays a real one, and only marks that nobody sees come in between.
    static func drawn(_ command: String, longest: Int) -> String {
        command.split(separator: " ", omittingEmptySubsequences: false).map { whole(String($0), longest, ["/", ","]) }.joined(separator: " ")
    }

    /// A part of a command in a text of its own.
    public static func whole(_ part: String) -> String { drawn(part, longest: 28) }

    private static func whole(_ word: String, _ longest: Int, _ signs: [Character]) -> String {
        if word.count <= longest { return word.map(String.init).joined(separator: "\u{2060}") }
        // No sign is left, as in a public key. Without a mark, the text system would add a hyphen.
        guard let sign = signs.first else { return word.map(String.init).joined(separator: "\u{200B}") }
        var parts = [""]
        for c in word {
            parts[parts.count - 1].append(c)
            if c == sign { parts.append("") }
        }
        return parts.filter { !$0.isEmpty }.map { whole($0, longest, Array(signs.dropFirst())) }.joined(separator: "\u{200B}")
    }
}
#endif
