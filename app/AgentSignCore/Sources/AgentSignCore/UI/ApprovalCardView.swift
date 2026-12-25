#if canImport(SwiftUI)
import SwiftUI

/// A control of the card, for a panel that moves the keyboard focus itself.
public enum CardControl: Hashable, Sendable {
    case toggle(Danger)
    case time(Int)
    case subject
    case fold(CardFold)
    case trust
    case details
    case unexpected
    case button(CardModel.Button.Action)
}

/// What the owner can do on the card. The caller changes its `CardState` and gives a new model.
public struct CardActions {
    /// Any button of the footer.
    public var press: (CardModel.Button.Action) -> Void
    public var pick: (Int) -> Void
    public var set: (Danger, Bool) -> Void
    public var showDetails: (Bool) -> Void
    /// "Show all" of the subject or the tag name: `CardChoices.subjectOpened`.
    public var openSubject: () -> Void
    /// "Show all" of another text: `CardChoices.opened`.
    public var open: (CardFold) -> Void
    /// Opens the sheet that trusts the host key. It never trusts by itself.
    public var trust: () -> Void
    /// "Did not expect this?"
    public var unexpected: () -> Void
    /// The notices do not fit (false), or their end was on the screen (true): `CardChoices.warningsSeen`.
    public var warningsSeen: (Bool) -> Void

    public init(press: @escaping (CardModel.Button.Action) -> Void = { _ in }, pick: @escaping (Int) -> Void = { _ in },
                set: @escaping (Danger, Bool) -> Void = { _, _ in }, showDetails: @escaping (Bool) -> Void = { _ in },
                openSubject: @escaping () -> Void = {}, open: @escaping (CardFold) -> Void = { _ in }, trust: @escaping () -> Void = {},
                unexpected: @escaping () -> Void = {}, warningsSeen: @escaping (Bool) -> Void = { _ in }) {
        self.press = press
        self.pick = pick
        self.set = set
        self.showDetails = showDetails
        self.openSubject = openSubject
        self.open = open
        self.trust = trust
        self.unexpected = unexpected
        self.warningsSeen = warningsSeen
    }

    /// Does what a press of the Space key does on this control.
    public func activate(_ c: CardControl, on m: CardModel) {
        switch c {
        case .toggle(let d): if let t = m.toggles.first(where: { $0.danger == d }), t.isEnabled { set(d, !t.isOn) }
        case .time(let s): if m.times.contains(where: { $0.seconds == s && $0.isEnabled }) { pick(s) }
        case .subject: openSubject()
        case .fold(let f): open(f)
        case .trust: trust()
        case .details: showDetails(!m.showsDetails)
        case .unexpected: unexpected()
        case .button(let a): if m.footer.buttons.contains(where: { $0.action == a && $0.isReady }) { press(a) }
        }
    }
}

extension CardModel {
    /// Every control that works now, in the order of the card.
    public var controls: [CardControl] {
        var out: [CardControl] = []
        if act?.subject.map({ $0.text.isCut && !$0.opened }) == true { out.append(.subject) }
        out += notices.compactMap(\.toggle).filter(\.isEnabled).map { .toggle($0.danger) }
        out += times.filter(\.isEnabled).map { .time($0.seconds) }
        out += grants.filter(\.isShown).compactMap(\.notice?.toggle).filter(\.isEnabled).map { .toggle($0.danger) }
        if message.count > Self.foldedLines, !isOpen(.message) { out.append(.fold(.message)) }
        if ChangedFilesView.folds(files ?? []), !isOpen(.files) { out.append(.fold(.files)) }
        out += checked.filter { $0.value.isCut && !isOpen(.checked($0.label)) }.map { .fold(.checked($0.label)) }
        if trustLink != nil { out.append(.trust) }
        out += claims.filter { ($0.isCommand ? $0.value.text.count > 150 : $0.cut.isCut) && !isOpen(.claim($0.label)) }.map { .fold(.claim($0.label)) }
        if hasDetails { out.append(.details) }
        if footer.link != nil { out.append(.unexpected) }
        return out + footer.buttons.filter(\.isReady).map { .button($0.action) }
    }
}

/// The approval card, the same on the iPhone and on the Mac. It draws a `CardModel` and decides
/// nothing. Give each request its own identity with `id(_:)`, so that nothing of the last one stays.
public struct ApprovalCardView<Extra: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.lessMotion) private var lessMotion
    @Environment(\.cardStartsAtNoticeEnd) private var startsAtNoticeEnd
    @Environment(\.cardFillsPanel) private var fills
    @AccessibilityFocusState private var spokenFocus: Part?
    @State private var heights = CardFit.Heights()
    @State private var fit = CardFit.full
    @State private var viewport: CGFloat = 0
    @State private var noticeEnd = CGFloat.infinity
    @State private var sawEnd = false
    /// The rows go on under the footer.
    @State private var hasMoreBelow = false
    /// The result that the footer has come to rest with.
    @State private var restsWith: String?

    private enum Part { case act, footer }
    private static var scroll: String { "card.scroll" }

    private let model: CardModel
    private let isSmall: Bool
    private let space: CGFloat
    private let focused: CardControl?
    private let note: String?
    private let hidesNote: Bool
    private let actions: CardActions
    private let extra: Extra
    private var demo: DemoLook?

    /// `isSmall`: the small panel of the Mac (`RequestPhase.usesSmallPanel`).
    /// `space`: the most height that the card may have. It is only as high as it needs to be.
    /// `focused`: the control that has the keyboard, when a panel moves the focus itself.
    /// `note`: a gray line under the buttons, on the iPhone. `hidesNote`: its room stays, so that the card does not
    /// get smaller when the request ends.
    /// `extra`: stands over the buttons, for example the field of a PIN.
    public init(_ model: CardModel, isSmall: Bool = false, space: CGFloat = .infinity, focused: CardControl? = nil, note: String? = nil, hidesNote: Bool = false,
                actions: CardActions, @ViewBuilder extra: () -> Extra) {
        self.model = model
        self.isSmall = isSmall
        self.space = space
        self.focused = focused
        self.note = note
        self.hidesNote = hidesNote
        self.actions = actions
        self.extra = extra()
    }

    public var body: some View {
        CardStack(space: space, fills: fills, holds: restsWith == model.footer.result?.words.fact ? nil : viewport) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: 0) {
                    if demo != nil { DemoBand() }
                    header
                        .padding(.horizontal, Theme.Size.cardPadding)
                        .padding(.top, demo == nil ? Theme.Size.cardPadding : Theme.Space.m)
                        .padding(.bottom, Theme.Size.headerToAct)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights.header = $0 }
                if isCompact { pinned }
            }
            if isSmall {
                NameText(model.oneLine).textRole(.status)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Size.cardPadding)
                    .padding(.bottom, Theme.Space.l)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($spokenFocus, equals: .act)
            } else {
                if !isCompact, hasTop { top.padding(.horizontal, Theme.Size.cardPadding) }
                if isCompact || hasMiddle { scrollingPart.layoutValue(key: CardStack.Scrolls.self, value: true) }
                if !hasMiddle, !isCompact, hasTop { Color.clear.frame(height: Theme.Space.l) }
            }
            CardFooter(model.footer, focused: focused, note: note, hidesNote: hidesNote, press: actions.press, openLink: actions.unexpected) { extra }
                .with(demo?.buttons ?? [])
                .padding(.horizontal, Theme.Size.cardPadding)
                .padding(.bottom, Theme.Size.cardPadding)
                .accessibilityFocused($spokenFocus, equals: .footer)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights.footer = $0 }
                // From the small panel to the card, the old buttons must not lie over the request while they fade.
                .id(isSmall)
                .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.14).delay(0.06)), removal: .identity))
        }
        .modifier(CardPage(width: isSmall))
        .task(id: model.footer.result?.words.fact) {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if !Task.isCancelled { restsWith = model.footer.result?.words.fact }
        }
        .animation(lessMotion ? nil : .snappy(duration: 0.2), value: model.showsDetails)
        .onChange(of: heights) { fit = fit.after(heights, middle: Theme.Size.cardMiddle, space: space) }
        // Only these two can make the card full again.
        .onChange(of: space) { fit = CardFit(heights, middle: Theme.Size.cardMiddle, space: space) }
        .onChange(of: size) { fit = .full }
        .onChange(of: endIsOnScreen, initial: true) { if endIsOnScreen { sawEnd = true } }
        // Another warning must be read too.
        .onChange(of: model.notices.map(\.fact)) { sawEnd = endIsOnScreen }
        .onChange(of: mustRead, initial: true) { actions.warningsSeen(!mustRead) }
        .onAppear { spokenFocus = .act }
        .onChange(of: model.footer.result?.words.fact) { _, fact in
            guard let fact else { return }
            AccessibilityNotification.Announcement(fact).post()
            spokenFocus = .footer
        }
        .onChange(of: model.footer.isShort) { _, short in
            if short, model.footer.time != nil { AccessibilityNotification.Announcement(CardText.fifteenSeconds).post() }
        }
    }

    // MARK: Fit

    private var isCompact: Bool { fit == .compact && !isSmall }

    /// The notices that show, in the order of the card.
    private var shownNotices: [CardModel.NoticeItem] { model.notices + model.grants.filter(\.isShown).compactMap(\.notice) }

    /// Nobody may approve before the end of the notices, or of the times and what they mean, was on the screen.
    private var mustRead: Bool {
        isCompact && !sawEnd && (!shownNotices.isEmpty || !model.times.isEmpty)
    }

    /// One point of room, because the end of a scroll is not always a whole number.
    private var endIsOnScreen: Bool { isCompact && viewport > 0 && noticeEnd <= viewport + 1 }

    @ViewBuilder private var pinned: some View {
        let mayPin = model.pinnedLine != nil || model.grants.contains { $0.notice != nil }
        if mayPin {
            // The line keeps its room when no notice shows, so another time moves nothing.
            PinnedLine(text: model.pinnedLine ?? " ", level: shownNotices.map(\.level).max() ?? .notice)
                .opacity(model.pinnedLine == nil ? 0 : 1)
                .accessibilityHidden(true)
                .padding(.horizontal, Theme.Size.cardPadding)
                .padding(.bottom, Theme.Space.s)
        }
        Hairline(inset: Theme.Size.cardPadding)
    }

    // MARK: Header and act

    private var header: some View {
        let kind = HStack(spacing: Theme.Space.s) {
            Icon(model.header.symbol, .cardHeader, color: Theme.Ink.secondary)
            Text(verbatim: model.header.kind).textRole(.kind)
        }
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
                kind
                Spacer(minLength: 0)
                relay
            }
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                kind
                relay
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .dynamicTypeSize(Theme.TextLimit.header)
        .speaks(demo == nil ? model.header.spoken : "\(model.header.kind), Demo")
    }

    @ViewBuilder private var relay: some View {
        if let name = demo == nil ? model.header.relay : "Demo" { Text(verbatim: Theme.drawnName(name)).textRole(.groupHeader) }
    }

    private var hasTop: Bool { model.act != nil || !model.notices.isEmpty || !model.times.isEmpty }

    /// The act, the notices, the times and what they mean. All of it is fixed while it fits.
    private var top: some View {
        VStack(alignment: .leading, spacing: Theme.Size.blockGap) {
            if let act = model.act { self.act(act) }
            if !model.notices.isEmpty {
                NoticeBlock(model.notices, focused: focused, set: actions.set).background(alignment: .bottom) { if model.times.isEmpty { endMark } }
            }
            if !model.times.isEmpty {
                TimePicker(model.times, focused: focused, pick: actions.pick)
                GrantBlock(model.grants, title: model.checkedTitle, line: model.sessionsLine, focused: focused, set: actions.set)
                    .background(alignment: .bottom) { endMark }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heights.top = $0 }
    }

    /// One point at the end of the last notice. Its place says if that end is on the screen.
    private var endMark: some View {
        Color.clear.frame(height: 1).id(Self.scroll)
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(Self.scroll)).maxY } action: { noticeEnd = $0 }
    }

    private func act(_ act: CardModel.Act) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            ZStack(alignment: .topLeading) {
                // Room for the longest time, so a new one moves nothing.
                ForEach(model.grants, id: \.seconds) { lines($0.act).hidden() }
                lines(act.lines)
            }
            if let s = act.subject, isCompact || !s.opened || !s.text.isCut { subject(s) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func lines(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(lines.indices, id: \.self) { NameText(lines[$0]).textRole(.act) }
        }
        .speaks((demo == nil ? "" : "Demo. ") + lines.joined(separator: " "))
        .accessibilityAddTraits(.isHeader)
        .accessibilityFocused($spokenFocus, equals: .act)
    }

    /// The text that the agent chose, under our own sentence, in quotes and in a lighter weight.
    @ViewBuilder private func subject(_ s: CardModel.Subject) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            LongText(s.drawn).textRole(.subject, color: s.isMissing ? Theme.Ink.secondary : nil)
                // Stacked accents stay under our sentence.
                .clipped()
            if s.text.isCut, !s.opened {
                CardLink(text: CardText.moreCharacters(s.text.more), identifier: "card.subject", isFocused: focused == .subject, action: actions.openSubject)
            }
        }
    }

    // MARK: The part that scrolls

    private var openedSubject: CardModel.Subject? {
        guard !isCompact, let s = model.act?.subject, s.opened, s.text.isCut else { return nil }
        return s
    }

    private var hasChecked: Bool { !model.message.isEmpty || !model.checked.isEmpty || model.trustLink != nil }
    private var hasMiddle: Bool { openedSubject != nil || model.from != nil || hasChecked || model.reason != nil || !model.claims.isEmpty || model.hasDetails }

    private var scrollingPart: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Size.blockGap) {
                    if isCompact { top }
                    if let s = openedSubject { subject(s) }
                    if hasChecked { checked }
                    // In a commit the text and the files come first.
                    if let from = model.from {
                        VStack(alignment: .leading, spacing: Theme.Size.groupHeaderGap) {
                            GroupHeader(model.fromTitle)
                            FactGroup([from])
                        }
                    }
                    if let reason = model.reason { FactGroup([reason], isOpen: { _ in true }) }
                    if !model.claims.isEmpty {
                        ClaimGroup(model.claims, focused: focused,
                                   isOpen: { model.isOpen(.claim($0.label)) }, showAll: { actions.open(.claim($0.label)) })
                    }
                    if model.hasDetails {
                        CardLink(text: model.detailsLink, identifier: "card.details", isFocused: focused == .details, chevron: model.showsDetails) {
                            actions.showDetails(!model.showsDetails)
                        }
                    }
                }
                .modifier(CardWidth())
                .padding(.top, isCompact ? Theme.Space.m : hasTop ? Theme.Size.blockGap : 0)
                .padding(.bottom, Theme.Space.l)
                .onGeometryChange(for: Bool.self) { g in
                    guard let seen = g.bounds(of: .named(Self.scroll)) else { return false }
                    return g.size.height - Theme.Space.l > seen.maxY + 1
                } action: { hasMoreBelow = $0 }
            }
            .coordinateSpace(.named(Self.scroll))
            // A line that is cut in half looks like the end of the text.
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [Theme.cardPage.opacity(0), Theme.cardPage], startPoint: .top, endPoint: .bottom)
                    .frame(height: Theme.Size.scrollFade)
                    .opacity(hasMoreBelow ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(isCompact ? .visible : .automatic)
            .scrollIndicatorsFlash(onAppear: true)
            .onChange(of: isCompact, initial: true) {
                if startsAtNoticeEnd, isCompact { DispatchQueue.main.async { reader.scrollTo(Self.scroll, anchor: .bottom) } }
            }
        }
    }

    private var checked: some View {
        VStack(alignment: .leading, spacing: Theme.Size.groupHeaderGap) {
            GroupHeader(model.checkedTitle)
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                if !model.message.isEmpty {
                    MessageBlock(model.message, isOpen: model.isOpen(.message), isFocused: focused == .fold(.message)) { actions.open(.message) }
                }
                if let files = model.files {
                    ChangedFilesView(files, isOpen: model.isOpen(.files), isFocused: focused == .fold(.files)) { actions.open(.files) }
                }
                if !model.checked.isEmpty || model.trustLink != nil {
                    FactGroup(model.checked, link: model.trustLink, focused: focused, isOpen: { model.isOpen(.checked($0.label)) },
                              showAll: { actions.open(.checked($0.label)) }, openLink: actions.trust)
                }
            }
        }
    }
}

extension ApprovalCardView where Extra == EmptyView {
    public init(_ model: CardModel, isSmall: Bool = false, space: CGFloat = .infinity, focused: CardControl? = nil, note: String? = nil, hidesNote: Bool = false,
                actions: CardActions) {
        self.init(model, isSmall: isSmall, space: space, focused: focused, note: note, hidesNote: hidesNote, actions: actions) { EmptyView() }
    }

    /// The card of the demo, with its band.
    init(_ model: CardModel, look: DemoLook, space: CGFloat, actions: CardActions) {
        self.init(model, space: space, actions: actions)
        demo = look
    }
}

/// The rows keep the width of the card. A scroll bar of the Mac that always shows would take some of
/// it, and has room in the margin.
private struct CardWidth: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content.frame(width: Theme.Size.cardWidth - 2 * Theme.Size.cardPadding, alignment: .leading)
            .padding(.leading, Theme.Size.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        #else
        content.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, Theme.Size.cardPadding)
        #endif
    }
}

/// The page of the card. It is opaque on every system. On the iPhone the system clips it.
private struct CardPage: ViewModifier {
    @Environment(\.cardFillsPanel) private var fills
    @Environment(\.displayScale) private var displayScale
    let width: Bool

    func body(content: Content) -> some View {
        #if os(macOS)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        content
            .frame(width: width ? Theme.Size.smallPanelWidth : Theme.Size.cardWidth)
            .frame(minWidth: fills ? 0 : nil, maxWidth: fills ? .infinity : nil, minHeight: fills ? 0 : nil, maxHeight: fills ? .infinity : nil, alignment: .top)
            .background(Theme.cardPage)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Theme.cardEdge, lineWidth: 1))
        #else
        content.background(Theme.cardPage)
        #endif
    }
}

/// The parts of the card, one under the other. The card is as high as it needs to be, and at most
/// `space`. The part that scrolls gives its height first.
struct CardStack: Layout {
    struct Scrolls: LayoutValueKey { static let defaultValue = false }
    let space: CGFloat
    /// It takes all the height that there is, so that the buttons stay at the end of a panel that moves to
    /// another size.
    var fills = false
    /// The height of the part that scrolls, while the panel still grows for a higher footer. So the panel opens over
    /// the new footer, and hides nothing of the request before that.
    var holds: CGFloat?

    private func heights(_ subviews: Subviews, width: CGFloat, limit: CGFloat, fills: Bool) -> [CGFloat] {
        var all = subviews.map { $0.sizeThatFits(.init(width: width, height: nil)).height }
        let over = all.reduce(0, +) - limit
        let isWhole = over + limit <= space
        if over > 0 || fills, let i = subviews.firstIndex(where: { $0[Scrolls.self] }) { all[i] = max(fills && isWhole ? holds ?? 0 : 0, all[i] - over) }
        return all
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions(by: CGSize(width: 361, height: 0)).width
        let limit = min(space, proposal.height ?? .infinity)
        let wanted = heights(subviews, width: width, limit: limit, fills: false).reduce(0, +)
        return CGSize(width: width, height: fills ? proposal.height ?? wanted : wanted)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for (view, height) in zip(subviews, heights(subviews, width: bounds.width, limit: bounds.height, fills: fills)) {
            view.place(at: CGPoint(x: bounds.minX, y: y), proposal: .init(width: bounds.width, height: height))
            y += height
        }
    }
}

/// Gives the first view the room that there is, and the second one the height that the first wants.
struct WantedHeight: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: .init(bounds.size))
        let wanted = subviews[0].sizeThatFits(.init(width: bounds.width, height: nil)).height
        subviews[1].place(at: bounds.origin, proposal: .init(width: 0, height: wanted))
    }
}

// MARK: - The panel of the Mac

private struct CardFillsPanelKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The panel sets the size of the card, and not the card. Then the page of the card is as large as the panel in
    /// each moment of a change.
    var cardFillsPanel: Bool {
        get { self[CardFillsPanelKey.self] }
        set { self[CardFillsPanelKey.self] = newValue }
    }
}

// MARK: - For samples and tests

private struct StartsAtNoticeEndKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// A compact card opens at the end of its notices. For pictures only.
    var cardStartsAtNoticeEnd: Bool {
        get { self[StartsAtNoticeEndKey.self] }
        set { self[StartsAtNoticeEndKey.self] = newValue }
    }
}
#endif
