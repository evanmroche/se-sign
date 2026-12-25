#if os(macOS)
import AgentSignCore
import AppKit
import SwiftUI

/// A small gray label with a grouped list under it.
struct DeskSection<Content: View>: View {
    let title: String
    let content: Content
    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(title)
            GroupedList { content }
        }
    }
}

/// One row of a grouped list.
struct DeskRow<Content: View>: View {
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.rowPadding)
    }
}

/// A hairline between the rows of a grouped list.
struct Hairline: View {
    var body: some View {
        Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 12)
    }
}

/// A monospaced value, such as a URL or a fingerprint, with a copy button.
struct MonoLine: View {
    let text: String
    var copies: String?

    var body: some View {
        HStack(spacing: 6) {
            Text(text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Button {
                DeskPasteboard.copy(copies ?? text)
            } label: {
                Image(systemName: "doc.on.doc").font(.caption)
            }
            .buttonStyle(.borderless)
            .help("Copy")
        }
    }
}

enum DeskPasteboard {
    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }
}

// The colors of what the snapshot says. The menu and the window use the same ones.

extension DeskSnapshot.Level {
    var color: Color {
        switch self {
        case .online: return Theme.online
        case .idle: return Theme.idle
        case .warning: return Theme.warning
        }
    }
}

extension DeskSnapshot.RelayInfo {
    var color: Color {
        switch reachable {
        case true?: return Theme.online
        case false?: return Theme.warning
        case nil: return Theme.idle
        }
    }
}

extension DeskSnapshot.Recent {
    var color: Color {
        // Never from the text: it holds a title that the relay's machine chose.
        switch outcome {
        case .approved, .approvedElsewhere: return Theme.online
        case .refused, .failed: return Theme.danger
        case .keyMissing: return Theme.warning
        case .denied, .ended: return Theme.idle
        }
    }
}
#endif
