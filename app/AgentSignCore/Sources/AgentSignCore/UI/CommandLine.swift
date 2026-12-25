#if canImport(SwiftUI)
import SwiftUI

/// A command that the owner types on another machine, on a line of its own. The copied text is
/// one line, whatever the breaks here.
public struct CommandRow: View {
    private let command: String
    private let name: String

    /// `name`: what VoiceOver says after "Copy".
    public init(_ command: String, name: String = "the command") { (self.command, self.name) = (command, name) }

    public var body: some View {
        HStack(spacing: 0) {
            // As it is: a drawn hyphen that is no hyphen would be typed wrong.
            Text(verbatim: command)
                .textRole(.value, mono: true)
                .accessibilityTextContentType(.sourceCode)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, Theme.Space.s)
            CopyButton(command, name: name)
        }
        .padding(.leading, Theme.Space.m)
        .background(Theme.cardSurface, in: RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
        .modifier(ContrastBorder(radius: Theme.Radius.block))
    }
}
#endif
