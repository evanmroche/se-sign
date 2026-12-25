import AgentSignCore
import SwiftUI

/// The frame of every sheet with a form or a card: as tall as its content, up to the full height, where the
/// owner can always drag it. `title`: for the bar. Nil: no bar. The buttons in the bar come from the content.
struct SheetFrame<Content: View>: View {
    @State private var bar: CGFloat = 0
    @State private var detent: PresentationDetent = .medium
    private let title: String?
    private let height: CGFloat
    private let content: (_ bar: CGFloat) -> Content

    /// `height`: what the content wants. 0: not known yet. `content`: gets the height of the bar.
    init(_ title: String?, height: CGFloat, @ViewBuilder content: @escaping (_ bar: CGFloat) -> Content) {
        self.title = title
        self.height = height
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
        .presentationDetents(height > 0 ? [.height(fit), .large] : [.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.cardPage)
        .onChange(of: fit) {
            // A sheet that the owner dragged to full height stays there.
            if detent != .large { detent = .height(fit) }
        }
    }

    private var fit: CGFloat { height + bar }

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
    let button: String?
    let run: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            ResultLine(.init(words))
            if let button {
                VStack(spacing: Theme.Space.s) {
                    SheetButton(button, action: run)
                    SheetButton("Close", .neutral, action: close)
                }
            } else {
                SheetButton("Done", action: close)
            }
        }
    }
}
