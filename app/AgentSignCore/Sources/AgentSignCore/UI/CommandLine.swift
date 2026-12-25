#if canImport(SwiftUI)
import SwiftUI

/// A command that the owner types on another machine, on a line of its own. The copied text is
/// one line, whatever the breaks here.
public struct CommandRow: View {
    @Environment(\.dynamicTypeSize) private var size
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
        // In large text the command needs the whole width.
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .trailing, spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            Text(verbatim: Self.drawn(command, longest: width > 0 && ten > 0 ? Int(width / ten * 10 + 0.01) : 28))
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

    /// The command in lines of at most `longest` letters. The breaks are ours: the text system breaks at a
    /// hyphen, which could be typed as a space, and not before a "/".
    ///
    /// A line ends at a space. A word that is longer than a line also breaks after a "/". When that is
    /// not enough, as in the largest text or a public key, the next signs help, and at last each letter.
    static func drawn(_ command: String, longest: Int) -> String {
        let longest = max(longest, 1)
        var lines = [""]
        for word in command.split(separator: " ", omittingEmptySubsequences: false) {
            var isFirst = true
            for part in parts(word, longest, ["/", ",", "=", "_", "-"]) {
                let gap = isFirst && !lines[lines.count - 1].isEmpty ? " " : ""
                if lines[lines.count - 1].count + gap.count + part.count <= longest { lines[lines.count - 1] += gap + part } else { lines.append(String(part)) }
                isFirst = false
            }
        }
        return lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func parts(_ word: Substring, _ longest: Int, _ signs: [Character]) -> [Substring] {
        if word.count <= longest { return [word] }
        guard let sign = signs.first else { return [word.prefix(longest)] + parts(word.dropFirst(longest), longest, []) }
        var out: [Substring] = [], start = word.startIndex
        for i in word.indices where word[i] == sign {
            // The first "/" of a path stays with its folder.
            if sign == "/", i == word.startIndex || word[word.index(before: i)] == "=" { continue }
            let end = word.index(after: i)
            out.append(word[start..<end])
            start = end
        }
        if start < word.endIndex { out.append(word[start...]) }
        return out.flatMap { parts($0, longest, Array(signs.dropFirst())) }
    }
}
#endif
