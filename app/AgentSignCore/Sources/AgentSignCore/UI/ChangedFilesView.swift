#if canImport(SwiftUI)
import SwiftUI

/// The files that a commit changes: the first ones, then all of them. Each row says what happened to
/// the file, and always shows the end of its path.
struct ChangedFilesView: View {
    static let folded = 5
    /// The most characters of a path before its middle is left out.
    private static let maxPath = 90
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric(relativeTo: .footnote) private var scale: CGFloat = 1
    private let files: [FileLine]
    private let isOpen: Bool
    private let isFocused: Bool
    private let showAll: () -> Void

    init(_ files: [FileLine], isOpen: Bool, isFocused: Bool = false, showAll: @escaping () -> Void) {
        self.files = files
        self.isOpen = isOpen
        self.isFocused = isFocused
        self.showAll = showAll
    }

    var body: some View {
        CheckedSurface {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                let header = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Theme.Size.labelGap))
                header {
                    Text("Changes").textRole(.note).frame(width: size.isAccessibilitySize ? nil : Theme.Size.labelColumn * scale, alignment: .leading)
                    Text(verbatim: CardText.filesChanged(files.count)).textRole(.value)
                }
                .accessibilityElement(children: .combine)
                if isOpen, files.count > Self.folded {
                    // A commit can change 2000 files.
                    LazyVStack(alignment: .leading, spacing: Theme.Space.xs) { rows(files.count) }
                } else if !files.isEmpty {
                    VStack(alignment: .leading, spacing: Theme.Space.xs) { rows(min(files.count, Self.folded)) }
                }
                if !isOpen, files.count > Self.folded {
                    CardLink(text: CardText.moreFiles(files.count - Self.folded), identifier: "card.files", isFocused: isFocused, action: showAll)
                }
            }
            .padding(Theme.rowPadding)
        }
    }

    private func rows(_ n: Int) -> some View {
        ForEach(0..<n, id: \.self) { i in
            row(files[i])
                .modifier(CopyMenu(text: files[i].path))
                .speaks(files[i].spoken)
        }
    }

    @ViewBuilder private func row(_ f: FileLine) -> some View {
        if size.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) { symbol(f); word(f) }
                LongText(FileLine.drawn(isOpen ? f.path : f.short(Self.maxPath))).textRole(.value)
            }
        } else {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                symbol(f)
                // Long words stand under the path, so that they take no room from it.
                let isLong = f.word.count > 17
                VStack(alignment: .leading, spacing: 0) {
                    if isOpen { LongText(FileLine.drawn(f.path)).textRole(.value) } else { folded(f) }
                    if isLong { word(f) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !isLong { word(f).fixedSize() }
            }
        }
    }

    /// One line: the first form that fits.
    private func folded(_ f: FileLine) -> some View {
        ViewThatFits(in: .horizontal) {
            ForEach(f.forms.indices, id: \.self) { i in
                let form = f.forms[i]
                (Text(verbatim: FileLine.drawn(form.folder)).foregroundColor(Theme.Ink.secondary) + Text(verbatim: FileLine.drawn(form.name)))
                    .textRole(.value)
                    // When not even the shortest form fits, it takes two lines.
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func symbol(_ f: FileLine) -> some View { Icon(f.symbol, .cardRow, color: Theme.Ink.secondary) }
    private func word(_ f: FileLine) -> some View { Text(verbatim: f.word).textRole(.note) }
}
#endif
