import AgentSignCore
import SwiftUI

/// A sheet that opens as tall as its content. With large text it scrolls, and the owner can always drag it
/// to full height. `title`: in the bar, with the buttons that the content puts there.
struct FitSheet<Content: View>: View {
    @State private var height: CGFloat = 0
    @State private var bar: CGFloat = 0
    @State private var detent: PresentationDetent = .medium
    /// The content had no room, so full height was not the choice of the owner.
    @State private var isForced = false
    private let title: String?
    private let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        Group {
            if let title {
                NavigationStack { page.navigationTitle(title).navigationBarTitleDisplayMode(.inline) }
            } else {
                page
            }
        }
        .presentationDetents(height == 0 ? [.medium, .large] : fits ? [.height(fit), .large] : [.large], selection: $detent)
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
    private var fits: Bool { fit < UIScreen.main.bounds.height * 0.8 }

    private var page: some View {
        ScrollView {
            content
                .padding(.horizontal, Theme.Space.l)
                .padding(.top, title == nil ? Theme.Space.xl + Theme.Space.m : Theme.Space.s)
                .padding(.bottom, Theme.Space.l)
                .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.cardPage)
        .onGeometryChange(for: CGFloat.self) { ceil($0.safeAreaInsets.top) } action: { bar = $0 }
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
                DisclosureGroup {
                    LongDetail(text: detail)
                } label: {
                    Text("Technical reason").textRole(.value, color: Theme.Ink.link).fontWeight(.medium).multilineTextAlignment(.leading)
                }
                .tint(Theme.Ink.link)
            }
            VStack(spacing: Theme.Space.s) {
                if let button { SheetButton(button, action: run) }
                SheetButton("Close", .neutral, action: close)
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
