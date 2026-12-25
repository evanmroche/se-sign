import AgentSignCore
import SwiftUI

/// The first start, with the state of the app.
struct SetupView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @State private var keyStep = SetupPage.KeyStep.ready
    @State private var isAsking = false
    let home: HomeSnapshot
    let setup: SetupModel

    var body: some View {
        Group {
            if setup.current == nil {
                SetupDonePage(relay: home.relays.last?.relay.name ?? "", keys: model.keyInstalls, open: { model.path = [$0] }, done: { model.finishSetup() })
            } else {
                SetupPage(setup: setup, relays: home.relays, words: home.words, keyStep: keyStep, isAsking: isAsking,
                          hasDemo: model.openDemo != nil, act: act)
            }
        }
        // The owner can come back from Settings with a passcode or Face ID.
        .onChange(of: phase, initial: true) {
            guard phase == .active, keyStep != .making else { return }
            if let why = model.keyObstacle() { keyStep = .blocked(why) } else if case .blocked = keyStep { keyStep = .ready }
        }
    }

    private func act(_ a: SetupPage.Action) {
        switch a {
        case .makeKeys:
            keyStep = .making
            Task { keyStep = await model.makeMissingKeys(quiet: true).map { .failed($0) } ?? .ready }
        case .openSettings: if let u = URL(string: UIApplication.openSettingsURLString) { openURL(u) }
        case .openNotices: model.perform(.openSettings)
        case .install: model.path = [.serverSteps(0)]
        case .scan: model.screens.show(.scan)
        case .paste: model.screens.show(.paste)
        case .banners:
            guard let r = home.relays.last(where: { $0.banners == .notAsked }) ?? home.relays.last else { return }
            isAsking = true
            Task {
                await model.askBanners(rk: r.id)
                isAsking = false
            }
        case .demo: model.perform(.tryDemo)
        case .skip(let step): model.skip(step)
        }
    }
}

/// Three steps on one screen: keys, relay, banners. Only the step that comes now has a button.
struct SetupPage: View {
    enum KeyStep: Equatable {
        case ready, making
        case failed(Words)
        /// iOS makes no key now. Its settings can change that.
        case blocked(Words)
    }

    enum Action { case makeKeys, openSettings, openNotices, install, scan, paste, banners, demo, skip(SetupStep) }

    @Environment(\.dynamicTypeSize) private var size
    let setup: SetupModel
    let relays: [RelayState]
    var words = DeviceWords.iPhone
    var keyStep = KeyStep.ready
    /// The relay is asked now if it can send banners.
    var isAsking = false
    var hasDemo = false
    var act: (Action) -> Void = { _ in }

    static let tile: CGFloat = 64

    var body: some View {
        ScrollViewReader { scroll in
            // In large text the next step can be under the screen.
            steps.onChange(of: setup.current) { _, now in withAnimation { scroll.scrollTo(now) } }
        }
        .background(Theme.background)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let now = setup.current {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Skip") { act(.skip(now)) }.disabled(keyStep == .making)
                }
            }
        }
    }

    private var steps: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    AgentSignTile(size: Self.tile).padding(.bottom, Theme.Space.s)
                    NameText("Set up Agent Sign").textRole(.pageTitle).accessibilityAddTraits(.isHeader)
                    // In large text, the step that comes now needs the room.
                    if setup.current == .keys || !size.isAccessibilitySize {
                        NameText("Your coding agent asks before it logs in to a server or signs a commit. You approve here, with \(words.biometry.rawValue).")
                            .textRole(.row, color: Theme.Ink.secondary)
                    }
                }
                .padding(.horizontal, Theme.Space.xs)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(setup.steps.indices, id: \.self) { i in
                        if i > 0 { Hairline() }
                        step(setup.steps[i], number: i + 1).padding(Theme.Space.l).id(Optional(setup.steps[i].step))
                    }
                }
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                if hasDemo, setup.steps.contains(where: { $0.step == .pair && $0.state != .done }) {
                    TextButton("Try the demo") { act(.demo) }.frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.bottom, Theme.Space.xl)
        }
    }

    // MARK: Steps

    @ViewBuilder private func step(_ s: SetupModel.Step, number: Int) -> some View {
        switch s.step {
        case .keys: keys(s.state, number)
        case .pair: pair(s.state, number)
        case .banners: banners(s.state, number)
        }
    }

    @ViewBuilder private func keys(_ state: SetupModel.StepState, _ number: Int) -> some View {
        if state == .done {
            SetupStepRow(number, state, "Keys made", nil)
        } else {
            SetupStepRow(number, state, "Make your keys", state == .now ? SetupModel.keysText : "Skipped") {
                if state == .now { keysNow }
            }
        }
    }

    @ViewBuilder private func pair(_ state: SetupModel.StepState, _ number: Int) -> some View {
        if state == .done {
            let one = relays.count == 1
            SetupStepRow(number, state, "\(names) \(one ? "is" : "are") paired", nil)
        } else {
            SetupStepRow(number, state, "Connect your server", state == .now ? "The relay is a small program on your server. It sends the requests here." : nil) {
                if state == .now { pairNow }
            }
        }
    }

    @ViewBuilder private func banners(_ state: SetupModel.StepState, _ number: Int) -> some View {
        if state == .done {
            let none = relays.allSatisfy { $0.banners == .notPossible }
            SetupStepRow(number, state, none ? "\(names) cannot send banners" : "Banners chosen", none ? "Keep the app open while your agent works." : nil, isOff: none) { EmptyView() }
        } else if state == .now, setup.noticesDenied {
            SetupStepRow(number, state, "Notifications are off", "If you skip this, you see requests only while this app is open.", isNotice: true) {
                SheetButton(CardText.turnOnInSettings) { act(.openNotices) }
            }
        } else {
            SetupStepRow(number, state, "Choose banners", state == .now ? PhoneText.whyBanners : nil) {
                if state == .now { SheetButton("Choose banners…", isRunning: isAsking) { act(.banners) } }
            }
        }
    }

    private var names: String { relays.count == 1 ? relays[0].relay.name : "\(relays.count) relays" }

    @ViewBuilder private var keysNow: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            ForEach(PhoneKey.defaults, id: \.raw) { k in
                KeyLine(symbol: HomeSnapshot.symbol(k.kind), name: k.label, use: SetupModel.use(k.kind))
            }
        }
        switch keyStep {
        case .ready: SheetButton("Make keys") { act(.makeKeys) }
        case .making: SheetButton("Making keys", isRunning: true) {}
        case .failed(let why):
            FieldNote(Self.text(why), isError: true)
            SheetButton("Try again") { act(.makeKeys) }
        case .blocked(let why):
            StatusNote(Self.text(why))
            SheetButton("Open Settings") { act(.openSettings) }
        }
    }

    @ViewBuilder private var pairNow: some View {
        part("First, install the relay", "Skip this if your server has it.") {
            SheetButton("Install it first", .neutral) { act(.install) }
        }
        part("Then pair it", "On your server, run this. Then scan the code that it shows.") {
            CommandRow("sudo agent-sign pair", isInRow: true)
            VStack(spacing: Theme.Space.s) {
                SheetButton(PairProblem.scanTitle, symbol: .camera) { act(.scan) }
                SheetButton("Paste a link instead", .neutral) { act(.paste) }
            }
        }
    }

    private func part<V: View>(_ title: String, _ text: String, @ViewBuilder content: () -> V) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            VStack(alignment: .leading, spacing: 2) {
                NameText(title).textRole(.noticeTitle, color: Theme.Ink.primary)
                NameText(text).textRole(.value, color: Theme.Ink.secondary)
            }
            content()
        }
    }

    static func text(_ w: Words) -> String {
        guard let s = w.sentence else { return w.fact }
        return w.fact + (w.fact.hasSuffix(".") ? " " : ". ") + s
    }
}

/// A numbered step: its number or its mark, a title, a gray text, and what to do now.
private struct SetupStepRow<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric(relativeTo: .headline) private var badge: CGFloat = 28
    let number: Int
    let state: SetupModel.StepState
    let title: String
    let text: String?
    let isNotice: Bool
    /// Done, and there is nothing to be glad about.
    let isOff: Bool
    let content: Content

    init(_ number: Int, _ state: SetupModel.StepState, _ title: String, _ text: String?, isNotice: Bool = false, isOff: Bool = false, @ViewBuilder content: () -> Content) {
        (self.number, self.state, self.title, self.text, self.isNotice, self.isOff) = (number, state, title, text, isNotice, isOff)
        self.content = content()
    }

    var body: some View {
        // In large text the words and the buttons need the whole width.
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.s))
            : AnyLayout(HStackLayout(alignment: .top, spacing: Theme.Space.m))
        layout {
            mark.frame(width: badge, height: badge).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    NameText(title).textRole(.button, color: state == .now || state == .done ? nil : Theme.Ink.secondary)
                        .accessibilityLabel(Text(verbatim: spoken))
                        .accessibilityAddTraits(.isHeader)
                    if let text { NameText(text).textRole(.value, color: Theme.Ink.secondary) }
                }
                .frame(maxWidth: .infinity, minHeight: badge, alignment: .leading)
                content
            }
        }
    }

    private var spoken: String {
        switch state {
        case .done: return "Step \(number), done. \(title)"
        case .skipped: return "Step \(number), skipped. \(title)"
        case .now, .later: return "Step \(number). \(title)"
        }
    }

    @ViewBuilder private var mark: some View {
        switch state {
        case .done where isOff: Image(.denied).resizable().scaledToFit().foregroundStyle(Theme.Dot.idle)
        case .done: Image(.approved).resizable().scaledToFit().foregroundStyle(Theme.Dot.ok)
        case .now where isNotice: Image(.notice).resizable().scaledToFit().foregroundStyle(Theme.Dot.warning)
        case .now: Circle().fill(Theme.Ink.primary).overlay { digit(Theme.surface) }
        case .later, .skipped: Circle().strokeBorder(Theme.controlBorder, lineWidth: 1.5).overlay { digit(Theme.Ink.secondary) }
        }
    }

    private func digit(_ c: Color) -> some View { Text(verbatim: "\(number)").textRole(.noticeTitle, color: c) }
}

private extension SetupStepRow where Content == EmptyView {
    init(_ number: Int, _ state: SetupModel.StepState, _ title: String, _ text: String?) { self.init(number, state, title, text) { EmptyView() } }
}

/// A key and what it is for.
private struct KeyLine: View {
    @ScaledMetric(relativeTo: .subheadline) private var column: CGFloat = Theme.Size.leadColumn
    let symbol: Symbols
    let name, use: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
            LeadSymbol(name: symbol.rawValue, color: Theme.Ink.secondary, column: column)
            VStack(alignment: .leading, spacing: 0) {
                NameText(name).textRole(.value)
                NameText(use).textRole(.note)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Something that the owner must do first. It is no fault, so it is not red.
private struct StatusNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Image(.notice).textRole(.value, color: Theme.Dot.warning).accessibilityHidden(true)
            NameText(text).textRole(.value)
        }
    }
}

/// A quiet button that is only text.
private struct TextButton: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(verbatim: title).textRole(.value, color: Theme.Ink.link).fontWeight(.medium).frame(minHeight: Theme.Size.hitArea)
        }
        .buttonStyle(PressStyle())
    }
}

// MARK: - The end

/// A public key that the owner installs, and where.
struct PublicKeyRow: Identifiable {
    let name, place, line: String
    var id: String { name }

    static func place(_ kind: KeyKind?) -> String {
        switch kind {
        case .git?: return "On GitHub, as a signing key"
        case .sshCA?: return "As cert-authority on each server"
        case .login?, nil: return "In ~/.ssh/authorized_keys on each server"
        }
    }

    /// The keys that exist now.
    @MainActor static func all(_ keys: PhoneKeys) -> [PublicKeyRow] {
        keys.signing.compactMap { e in Keys.sshLine(e.key).map { PublicKeyRow(name: e.key.label, place: place(e.key.kind), line: $0) } }
    }
}

/// The public keys. A tap opens the share sheet.
struct PublicKeyRows: View {
    let keys: [PublicKeyRow]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(keys) { k in
                if k.id != keys.first?.id { Hairline(inset: Theme.Space.l) }
                ShareLink(item: k.line, preview: SharePreview(k.name)) {
                    ListRow(lead: .symbol(.share), title: k.name, second: k.place)
                        .padding(EdgeInsets(top: Theme.Space.m, leading: Theme.Space.l, bottom: Theme.Space.m, trailing: Theme.Space.l))
                }
                .buttonStyle(PressStyle())
            }
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

struct PairedHeader: View {
    @ScaledMetric(relativeTo: .largeTitle) private var mark: CGFloat = 40
    let relay: String
    let text: String?
    let role: TextRole

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Image(.approved).resizable().scaledToFit().frame(width: mark, height: mark).foregroundStyle(Theme.Dot.ok)
                .padding(.bottom, Theme.Space.s).accessibilityHidden(true)
            NameText("\(relay) is paired").textRole(role).accessibilityAddTraits(.isHeader)
            if let text { NameText(text).textRole(.row, color: Theme.Ink.secondary) }
        }
    }
}

/// The last screen of the setup: what is left on the servers. The main button is the first step that is open.
struct SetupDonePage: View {
    let relay: String
    let keys: [KeyInstall]
    var open: (Route) -> Void = { _ in }
    let done: () -> Void

    var body: some View {
        let next = keys.next
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.xl) {
                PairedHeader(relay: relay, text: next == nil ? nil : InstallKeysPage.why, role: .pageTitle)
                    .padding(.horizontal, Theme.Space.xs)
                if !keys.isEmpty { list }
                tryIt
                VStack(spacing: Theme.Space.s) {
                    if let next {
                        SheetButton("Install the \(next.key.label)") { open(.installKey(next.id)) }
                        TextButton("Done, I do the rest later", action: done)
                    } else {
                        SheetButton("Done", action: done)
                    }
                }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.vertical, Theme.Space.xl)
        }
        .background(Theme.background)
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            header(keys.next == nil ? "Keys" : "Install the keys")
            VStack(spacing: 0) {
                ForEach(keys) { k in
                    if k.id != keys.first?.id { Hairline(inset: Theme.Space.l) }
                    Button { open(.installKey(k.id)) } label: { InstallRow(install: k, opens: true).padding(Self.padding) }.buttonStyle(PressStyle())
                }
            }
            .background(Theme.surface, in: Self.shape)
            if keys.next != nil {
                NameText("You find this list later on the first screen, under Keys.").textRole(.note).padding(.horizontal, Theme.Space.l)
            }
        }
    }

    private var tryIt: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            header("Then try it")
            Button { open(.serverSteps(1)) } label: {
                ListRow(lead: .symbol(.commit), title: "Sign a test commit on \(relay)", opens: true).padding(Self.padding)
            }
            .buttonStyle(PressStyle())
            .background(Theme.surface, in: Self.shape)
        }
    }

    private static let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
    private static let padding = EdgeInsets(top: Theme.Space.m, leading: Theme.Space.l, bottom: Theme.Space.m, trailing: Theme.Space.l)

    private func header(_ s: String) -> some View { ListHeader(s).padding(.horizontal, Theme.Space.l) }
}
