#if canImport(SwiftUI)
import SwiftUI
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Puts a text on the clipboard.
enum Clipboard {
    static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}

/// Copies a text, and shows a check for a moment.
public struct CopyButton: View {
    @State private var copies = 0
    @State private var copied = false
    private let text: String
    private let name: String

    /// `name`: what VoiceOver says after "Copy".
    public init(_ text: String, name: String) {
        self.text = text
        self.name = name
    }

    public var body: some View {
        Button {
            Clipboard.copy(text)
            copies += 1
        } label: {
            // Both symbols keep their room, so the text beside them does not move.
            ZStack {
                Icon(.copy, .control).opacity(copied ? 0 : 1)
                Icon(.copied, .control).opacity(copied ? 1 : 0)
            }
            .textRole(.note, color: Theme.Ink.link)
            .frame(minWidth: Theme.Size.hitArea, minHeight: Theme.Size.hitArea)
        }
        .buttonStyle(PressStyle())
        .accessibilityLabel(Text(verbatim: copied ? "Copied" : "Copy \(name)"))
        .task(id: copies) {
            guard copies > 0 else { return }
            copied = true
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            // A second copy starts the time again.
            if !Task.isCancelled { copied = false }
        }
    }
}

extension EnvironmentValues {
    /// False where a menu does not work: in a notification.
    public var offersCopy: Bool {
        get { self[OffersCopyKey.self] }
        set { self[OffersCopyKey.self] = newValue }
    }
}

private struct OffersCopyKey: EnvironmentKey {
    static let defaultValue = true
}

/// Copy with touch and hold, or with a right-click. It copies the real text, not the drawn one.
struct CopyMenu: ViewModifier {
    @Environment(\.offersCopy) private var offersCopy
    let text: String

    func body(content: Content) -> some View {
        if offersCopy {
            content.contentShape(Rectangle()).contextMenu {
                Button("Copy") { Clipboard.copy(text) }
            }
        } else {
            content
        }
    }
}
#endif
