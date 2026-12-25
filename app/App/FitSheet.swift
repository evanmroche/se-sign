import AgentSignCore
import SwiftUI

/// The frame of every sheet with a form or a card: as tall as its content, up to the full height, where the
/// owner can always drag it. `title`: for the bar. Nil: no bar. The buttons in the bar come from the content.
struct SheetFrame<Content: View>: View {
    @State private var bar: CGFloat = 0
    @State private var detent: PresentationDetent = .medium
    /// The content had no room, so full height was not the choice of the owner.
    @State private var isForced = false
    private let title: String?
    private let height: CGFloat
    private let limit: CGFloat
    private let content: (_ bar: CGFloat) -> Content

    /// `height`: what the content wants. 0: not known yet. `limit`: a higher one opens at full height.
    /// `content`: gets the height of the bar.
    init(_ title: String?, height: CGFloat, limit: CGFloat = UIScreen.main.bounds.height * 0.8, @ViewBuilder content: @escaping (_ bar: CGFloat) -> Content) {
        self.title = title
        self.height = height
        self.limit = limit
        self.content = content
    }

    var body: some View {
        Group {
            if let title {
                NavigationStack { page.navigationTitle(Text(verbatim: title)).navigationBarTitleDisplayMode(.inline) }
            } else {
                page
            }
        }
        // Also for the buttons in the bar.
        .tint(Theme.Ink.link)
        .presentationDetents(height == 0 && fits ? [.medium, .large] : fits ? [.height(fit), .large] : [.large], selection: $detent)
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.cardPage)
        .onChange(of: fit) {
            // A sheet that the owner dragged to full height stays there.
            if !fits {
                (detent, isForced) = (.large, true)
            } else if detent != .large || isForced {
                (detent, isForced) = (.height(fit), false)
            }
        }
    }

    private var fit: CGFloat { height + bar }
    /// A taller sheet than the screen would end over the lower edge.
    private var fits: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if Gallery.fullSheets { return false }
        #endif
        return fit < limit
    }

    private var page: some View {
        content(bar)
            .background(Theme.cardPage)
            .onGeometryChange(for: CGFloat.self) { ceil($0.safeAreaInsets.top) } action: { bar = $0 }
    }
}

/// A sheet with a form. With large text it scrolls.
struct FitSheet<Content: View>: View {
    @State private var height: CGFloat = 0
    private let title: String?
    private let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        SheetFrame(title, height: height) { _ in
            ScrollView {
                content
                    .padding(.horizontal, Theme.Space.l)
                    .padding(.top, title == nil ? Theme.Space.xl + Theme.Space.m : Theme.Space.s)
                    .padding(.bottom, Theme.Space.l)
                    .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
    }
}

/// How something that the owner did ended, and at most one next step.
struct NoticePage: View {
    let words: Words
    var detail: String?
    let button: String?
    let run: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            ResultLine(.init(words))
            if let detail {
                FoldRow("Technical reason") { LongDetail(text: detail) }
            }
            if let button {
                VStack(spacing: Theme.Space.s) {
                    // A push from a stranger is no reason to pair one.
                    if words == PhoneText.notPaired {
                        SheetButton("Close", action: close)
                        SheetButton(button, .neutral, action: run)
                    } else {
                        SheetButton(button, action: run)
                        SheetButton("Close", .neutral, action: close)
                    }
                }
            } else {
                // Blue after a success. Nothing to be glad about: gray.
                if words.tone == .ok { SheetButton("Done", action: close) } else { SheetButton("Close", .neutral, action: close) }
            }
        }
    }
}

/// A raw text of iOS, as it came.
private struct LongDetail: View {
    let text: String

    var body: some View {
        Text(verbatim: text).textRole(.note, mono: true).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, Theme.Space.s)
    }
}

/// A link that opens more under it, with the same thin gray chevron as the rows.
struct FoldRow<Content: View>: View {
    @Environment(\.lessMotion) private var lessMotion
    @State private var isOpen: Bool
    private let title: String
    private let content: Content

    init(_ title: String, isOpen: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
        _isOpen = State(initialValue: isOpen)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            Button { withAnimation(lessMotion ? nil : .snappy(duration: 0.2)) { isOpen.toggle() } } label: {
                HStack(spacing: Theme.Space.s) {
                    Text(verbatim: title).textRole(.value, color: Theme.Ink.link).fontWeight(.medium).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Icon(.opensPage, .accessory, color: Color(uiColor: .tertiaryLabel)).rotationEffect(.degrees(isOpen ? 90 : 0))
                }
                .frame(minHeight: Theme.Size.hitArea)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressStyle())
            .accessibilityValue(isOpen ? "Open" : "Closed")
            if isOpen { content }
        }
    }
}
