#if canImport(SwiftUI)
import SwiftUI

/// The shared look of every SE Sign screen: quiet and neutral, in the style of Tailscale's apps.
/// Neutral surfaces, small gray section labels, grouped rounded lists with hairline dividers,
/// a colored dot for status, and monospaced values. Orange stays for the app icon only.
public enum Theme {
    // Status colors, as Tailscale uses them: green for up, gray for idle, amber and red for trouble.
    public static let online = Color(red: 0.13, green: 0.77, blue: 0.37)
    public static let idle = Color(red: 0.62, green: 0.64, blue: 0.67)
    public static let warning = Color(red: 0.96, green: 0.62, blue: 0.04)
    public static let danger = Color(red: 0.94, green: 0.27, blue: 0.27)
    /// The accent for primary buttons and links (Tailscale's blue).
    public static let accent = Color(red: 0.29, green: 0.42, blue: 0.85)

    public static let cornerRadius: CGFloat = 10
    public static let rowPadding = EdgeInsets(top: 9, leading: 12, bottom: 9, trailing: 12)

    /// The UserDefaults key of the "Show details" toggle. On iOS it is in the App Group, so the
    /// app and the notification card share it. One value for every screen of a device.
    public static let showDetailsKey = "showDetails"
    /// The UserDefaults key of the desk's menu bar icon toggle.
    public static let showMenuBarIconKey = "showMenuBarIcon"

    public static var surface: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemGroupedBackground)
        #endif
    }

    public static var background: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemGroupedBackground)
        #endif
    }

    public static var hairline: Color { Color.primary.opacity(0.08) }
}

/// A small round status dot.
public struct StatusDot: View {
    let color: Color
    let size: CGFloat
    public init(_ color: Color, size: CGFloat = 8) {
        self.color = color
        self.size = size
    }
    public var body: some View {
        Circle().fill(color).frame(width: size, height: size)
    }
}

/// A small gray section label above a grouped list.
public struct SectionLabel: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }
}

/// A grouped, rounded list: rows on one surface, separated by hairlines.
public struct GroupedList<Content: View>: View {
    let content: Content
    public init(@ViewBuilder content: () -> Content) { self.content = content() }
    public var body: some View {
        VStack(spacing: 0) { content }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(Theme.hairline))
    }
}

/// The "Show details" / "Hide details" control. Bind it to an @AppStorage(Theme.showDetailsKey).
public struct DetailsToggle: View {
    @Binding var on: Bool
    public init(on: Binding<Bool>) { _on = on }
    public var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { on.toggle() }
        } label: {
            HStack(spacing: 4) {
                Text(on ? "Hide details" : "Show details")
                Image(systemName: "chevron.down").rotationEffect(.degrees(on ? 180 : 0))
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(Theme.accent)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(on ? "Hide details" : "Show details")
    }
}

extension Review.Row {
    /// True for values drawn in a monospaced font: fingerprints and hashes.
    public var isMono: Bool { style == .mono || label == "Host key" }

    /// The value as drawn. A long monospaced value with no spaces (a fingerprint) breaks into
    /// lines of 32 characters. Left to wrap on its own, the text system adds a hyphen that is
    /// not in the fingerprint.
    public var displayValue: String {
        guard isMono, value.count > 32, !value.contains(" ") else { return value }
        var lines: [Substring] = []
        var rest = value[...]
        while !rest.isEmpty {
            lines.append(rest.prefix(32))
            rest = rest.dropFirst(32)
        }
        return lines.joined(separator: "\n")
    }
}

extension Review {
    /// The rows to show. With details off: every warning, danger, and "VM says" row (the caller,
    /// the repo), the Author or Tagger row, and the first two other rows. A row that warns or that
    /// names who asks is never hidden.
    public func visibleRows(showDetails: Bool) -> [Row] {
        if showDetails { return rows }
        var plain = 0
        return rows.filter { r in
            if r.style == .warning || r.style == .danger || r.style == .vmSays { return true }
            if r.label == "Author" || r.label == "Tagger" { return true }
            plain += 1
            return plain <= 2
        }
    }

    /// The message lines to show. With details off: the first two, and a line that counts the rest.
    public func visibleBody(showDetails: Bool) -> [String] {
        if showDetails || body.count <= 2 { return body }
        return Array(body.prefix(2)) + ["+\(body.count - 2) more lines"]
    }

    /// True when the compact view hides at least one row or message line.
    public var hasDetails: Bool { visibleRows(showDetails: false).count < rows.count || body.count > 2 }
}
#endif
