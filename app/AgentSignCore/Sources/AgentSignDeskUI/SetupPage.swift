#if os(macOS)
import AgentSignCore
import SwiftUI

/// How far the setup is. What is there decides, so a key that was made elsewhere counts too.
struct SetupProgress: Equatable {
    enum Step: Int, CaseIterable, Identifiable {
        case keys = 1, relay, sample, agent
        var id: Self { self }
    }

    enum State: Equatable { case done, now, later, skipped }

    private(set) var states: [Step: State] = [:]
    /// The one step to do. nil: the setup is at its end.
    private(set) var current: Step?

    init(hasKeys: Bool, hasRelay: Bool, tried: Bool, wasAsked: Bool, skipped: Set<Step> = []) {
        let done: [Step: Bool] = [.keys: hasKeys, .relay: hasRelay, .sample: tried, .agent: wasAsked]
        for s in Step.allCases {
            let isDone = done[s] == true
            if isDone {
                states[s] = .done
            } else if skipped.contains(s) {
                states[s] = .skipped
            } else {
                states[s] = current == nil ? .now : .later
                current = current ?? s
            }
        }
    }

    /// This Mac can answer requests. The sample is only a look.
    var isReady: Bool { states[.keys] == .done && states[.relay] == .done }
}

extension DeskSnapshot {
    /// A request came, so an agent uses the relay. What the owner did here is no request.
    var wasAsked: Bool {
        !waiting.isEmpty || history.contains { if case .event = $0.content { return false } else { return true } }
    }
}

/// The first start, for a person who does not know the app: what it does, what a key is, and what a
/// relay is, each in one line. Nothing is made before a click, and every step can wait.
struct SetupPage: View {
    @EnvironmentObject private var navigation: DeskNavigation
    @AppStorage(DeskSettings.setupKey) private var setsUp = false
    @AppStorage(DeskSettings.setupSkipKey(.keys)) private var skipsKeys = false
    @AppStorage(DeskSettings.setupSkipKey(.relay)) private var skipsRelay = false
    @AppStorage(DeskSettings.setupSkipKey(.sample)) private var skipsSample = false
    @AppStorage(DeskSettings.setupSkipKey(.agent)) private var skipsAgent = false
    @AppStorage(DeskSettings.setupTriedKey) private var tried = false
    @AppStorage(DeskSettings.soundKey) private var sound = true
    @State private var asksForPassword = false
    @State private var sheet: KeyAction?
    @State private var help: ServerSetup.Topic?
    let desk: DeskSnapshot
    let actions: DeskActions

    private var progress: SetupProgress {
        let skipped = [(SetupProgress.Step.keys, skipsKeys), (.relay, skipsRelay), (.sample, skipsSample), (.agent, skipsAgent)].filter(\.1).map(\.0)
        return SetupProgress(hasKeys: !desk.keys.isEmpty, hasRelay: !desk.relays.isEmpty, tried: tried, wasAsked: desk.wasAsked, skipped: Set(skipped))
    }

    var body: some View {
        let p = progress
        DeskPage("Set up Agent Sign Desk") {
            if p.current == nil {
                DeskGroup { end(p) }
            } else {
                NameText("Your coding agent asks before it logs in to a server or signs a commit. You approve here, with Touch ID or a YubiKey.")
                    .textRole(.value, color: Theme.Ink.secondary)
                    .padding(.bottom, -Theme.Space.s)
            }
            DeskGroup {
                step(.keys, p) { keys }
                Hairline()
                step(.relay, p) { relay }
                Hairline()
                step(.sample, p) { sample }
                Hairline()
                step(.agent, p) { agent }
            }
        }
        .alert("Make keys that the login password guards?", isPresented: $asksForPassword) {
            Button("Use the login password") { make(allowPassword: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Anyone who knows the password can use them, for the whole life of the keys.")
        }
        .sheet(item: $sheet) { a in KeySheet(action: a, desk: desk, actions: actions) { sheet = nil } }
        .background(Color.clear.sheet(item: $help) { t in ServerHelpSheet(topic: t) { help = nil } })
    }

    private func end(_ p: SetupProgress) -> some View {
        StatusHeader(p.isReady ? .ok : .off, p.isReady ? "This Mac is ready" : "That is all for now",
                     text: p.isReady ? p.states[.agent] == .done ? "A card opens when an agent needs you. You can close this window." : "But no request comes before you connect your agent."
                         : "This Mac still needs a key and a relay. To go on, choose Set up… in the menu bar.",
                     steps: [.init("Done", isMain: true) { setsUp = false }])
            .padding(Theme.Space.m)
    }

    // MARK: The steps

    private static let words: [SetupProgress.Step: (title: String, meaning: String)] = [
        .keys: ("Make or add keys", "Your keys sign SSH logins and git commits."),
        .relay: ("Connect your server", "The relay is a small program on your server. It sends the requests here."),
        .sample: ("Try it", "See what a request looks like. The sample signs nothing."),
        .agent: ("Connect your agent", "A few commands on your server. Without them, no request comes."),
    ]

    private func step<More: View>(_ s: SetupProgress.Step, _ p: SetupProgress, @ViewBuilder more: () -> More) -> some View {
        let words = Self.words[s]!, state = p.states[s]!
        // As on the iPhone, only the step of now says what it is.
        return SetupStep(number: s.rawValue, state: state, title: state == .done ? done(s) : words.title, meaning: state == .now ? words.meaning : nil, skip: { skip(s) }) {
            // The commands stay here at the end: no other page has them.
            if state == .now || s == .agent && state == .skipped && p.isReady { more() }
        }
    }

    private func done(_ s: SetupProgress.Step) -> String {
        switch s {
        case .keys: return "Keys made"
        case .relay: return desk.relays.count == 1 ? "\(desk.relays[0].name) is paired" : "\(desk.relays.count) relays are paired"
        case .sample: return "You saw a sample request"
        case .agent: return "Your agent is connected"
        }
    }

    private func skip(_ s: SetupProgress.Step) {
        switch s {
        case .keys: skipsKeys = true
        case .relay: skipsRelay = true
        case .sample: skipsSample = true
        case .agent: skipsAgent = true
        }
    }

    @ViewBuilder private var relay: some View {
        if desk.keys.isEmpty {
            NameText("A pairing needs at least one key.").textRole(.value)
            Button("Go back to the keys") { skipsKeys = false }.prominent()
        } else {
            part("First, install the relay", "Skip this if your server has it.")
            Button("Install it first…") { help = .relay }
            part("Then pair it", "On your server, run this. Then paste the link that it shows.").padding(.top, Theme.Space.s)
            CommandRow("sudo agent-sign pair")
            Button("Paste the link…") { navigation.wantsPairing = true }.prominent()
        }
    }

    private func part(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            NameText(title).textRole(.noticeTitle, color: Theme.Ink.primary)
            NameText(text).textRole(.value, color: Theme.Ink.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var sample: some View {
        Toggle("Play a sound for a request", isOn: $sound).toggleStyle(.checkbox).tint(Theme.Fill.accent).textRole(.value)
        Button("Show a sample request") {
            actions.showSample()
            tried = true
        }
        .prominent()
    }

    /// The relay is there, but no program uses it yet. The step ends by itself with the first request.
    @ViewBuilder private var agent: some View {
        HStack(spacing: Theme.Space.s) {
            ProgressView().controlSize(.small)
            NameText("Waiting for the first request").textRole(.value, color: Theme.Ink.secondary)
        }
        .accessibilityElement(children: .combine)
        let show = Button("Show the commands…") { help = .agent }
        if skipsAgent { show } else { show.prominent() }
    }

    // MARK: The keys

    @ViewBuilder private var keys: some View {
        let offer = SetupKeys(desk)
        if let text = offer.text { NameText(text).textRole(.value) }
        if let c = offer.command { CommandRow(c) }
        let buttons = ForEach(Array(offer.acts.enumerated()), id: \.element) { i, act in
            if i == 0 { Button(act.title) { run(act) }.prominent() } else { Button(act.title) { run(act) } }
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.s) { buttons }
            VStack(alignment: .leading, spacing: Theme.Space.s) { buttons }
        }
        .disabled(desk.keyBusy)
        if desk.keyBusy, let work = desk.keyWork {
            HStack(spacing: Theme.Space.s) {
                ProgressView().controlSize(.small)
                Text(verbatim: work.text).textRole(.note)
            }
        } else if let message = desk.keyMessage, message.tone != .ok {
            NoticeNote(text: message.oneText)
        }
    }

    private func run(_ act: SetupKeys.Act) {
        switch act {
        case .makeMac, .tryAgain: make(allowPassword: false)
        case .password: asksForPassword = true
        case .add(let names): Task { @MainActor in for n in names { await actions.addFromYubiKey(n) } }
        case .load: sheet = .loadYubiKey
        case .makeYubiKey(let name): sheet = .createOnYubiKey(name)
        case .look: actions.readYubiKey()
        }
    }

    private func make(allowPassword: Bool) { Task { @MainActor in await actions.makeMacKeys(allowPassword) } }
}

/// What this Mac and its YubiKey can do for the first step. The first act is the main button.
struct SetupKeys: Equatable {
    enum Act: Hashable {
        case makeMac, tryAgain, password
        case add([String]), load, makeYubiKey(String)
        case look

        var title: String {
            switch self {
            case .makeMac: return "Make Mac keys"
            case .tryAgain: return "Try again"
            case .password: return "Use the login password…"
            case .add: return "Add the keys on this YubiKey"
            case .load: return "Load the YubiKey…"
            case .makeYubiKey: return "Make keys on the YubiKey…"
            case .look: return "Look for the YubiKey"
            }
        }
    }

    /// Only what the owner must do first.
    var text: String?
    var command: String?
    var acts: [Act]

    init(_ desk: DeskSnapshot) {
        let yk = desk.yubiKey, slots = desk.freeSlots.filter { $0.name != "yk-ca" }, loaded = slots.filter(\.inAgent).map(\.name)
        var yubiKey: Act?
        if yk.count == 1, let first = slots.first(where: { !$0.inAgent }) ?? slots.first {
            if !loaded.isEmpty {
                yubiKey = .add(loaded)
            } else if yk.loaded.isEmpty, !yk.isEmpty {
                yubiKey = .load
            } else {
                yubiKey = .makeYubiKey(first.name)
            }
        }
        if case .makeYubiKey? = yubiKey, yk.hasYkman == false { yubiKey = nil }
        // Only where a YubiKey is the one way: without ykman, nobody can make a key on it.
        let needsYkman = yk.count == 1 && yk.hasYkman == false && yubiKey == nil
        // Said before the click: the button leads to a command.
        let isEmpty = yk.isEmpty && yubiKey != nil ? "This YubiKey is empty. Its first key needs one command in Terminal." : nil
        let another = isEmpty != nil ? isEmpty : yk.count > 1 ? "Two YubiKeys are plugged in. Leave only one in to use it." : yk.count == 0 ? "To use a YubiKey, plug it in." : nil
        switch desk.macKeyTrouble {
        case nil:
            text = another
            acts = [.makeMac] + (yubiKey.map { [$0] } ?? [])
        case .touchID(let why)?:
            text = [why, another].compactMap { $0 }.joined(separator: " ")
            // A YubiKey that is there works now.
            acts = (yubiKey.map { [$0] } ?? []) + [.tryAgain, .password]
        case .other(let why)?:
            text = [why, another].compactMap { $0 }.joined(separator: " ")
            acts = [.tryAgain] + (yubiKey.map { [$0] } ?? [])
        case .noEnclave?:
            text = yk.count > 1 ? "This Mac has no Secure Enclave, so it needs a YubiKey. Two are plugged in: leave only one in."
                : yk.count == 0 ? "This Mac has no Secure Enclave, so it needs a YubiKey. Plug it in."
                : needsYkman ? "This Mac has no Secure Enclave, so it uses the YubiKey. To make keys on it, install ykman:"
                : ["This Mac has no Secure Enclave, so it uses the YubiKey.", isEmpty].compactMap { $0 }.joined(separator: " ")
            if needsYkman { command = "brew install ykman" }
            acts = yubiKey.map { [$0] } ?? [.look]
        }
    }
}

private extension View {
    /// The one blue button of the current step.
    func prominent() -> some View { buttonStyle(.borderedProminent).tint(Theme.Fill.accent) }
}

private struct SetupStep<More: View>: View {
    let number: Int
    let state: SetupProgress.State
    let title: String
    /// It is what a new person learns.
    let meaning: String?
    let skip: () -> Void
    @ViewBuilder let more: More

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.m) {
            mark.frame(width: Theme.Space.xl, height: Theme.Space.xl).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: Theme.Space.s) {
                        Text(verbatim: title).textRole(.resultTitle)
                        if state == .skipped { Text("Skipped").textRole(.note) }
                    }
                    if let meaning { NameText(meaning).textRole(.value, color: Theme.Ink.secondary) }
                }
                .frame(maxWidth: .infinity, minHeight: Theme.Space.xl, alignment: .leading)
                .speaks(spoken)
                // Beside the words, so that it does not look like one more way to do the step.
                .padding(.trailing, state == .now ? 60 : 0)
                .overlay(alignment: .topTrailing) {
                    if state == .now { Button("Skip", action: skip).accessibilityLabel("Skip this step") }
                }
                more
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Theme.Space.m)
    }

    private var spoken: String {
        let word = state == .done ? ", done" : state == .skipped ? ", skipped" : ""
        return "Step \(number)\(word). \(title)" + (meaning.map { ". \($0)" } ?? "")
    }

    @ViewBuilder private var mark: some View {
        switch state {
        case .done: Icon(.approved, .fit(Theme.Space.xl), color: Theme.Dot.ok)
        case .now: digit(Theme.Fill.onStrong).background(Theme.Fill.strong, in: Circle())
        case .later, .skipped: digit(Theme.Ink.secondary).overlay(Circle().strokeBorder(Theme.Dot.idle, lineWidth: 1.5))
        }
    }

    private func digit(_ color: Color) -> some View {
        Text(verbatim: "\(number)").textRole(.kind, color: color).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What to do on the server, with the commands of the guides. The same words as on the iPhone.
struct ServerHelpSheet: View {
    let topic: ServerSetup.Topic
    /// "Done", or the way back when it stands in another sheet.
    var button = "Done"
    let close: () -> Void

    var body: some View {
        let page = ServerSetup(words: .mac).page(topic)
        VStack(alignment: .leading, spacing: 0) {
            NameText(page.title).textRole(.status).accessibilityAddTraits(.isHeader).padding(Theme.Size.cardPadding)
            Hairline()
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.xl) {
                    ForEach(Array(page.steps.enumerated()), id: \.offset) { i, s in HelpStepRow(number: i + 1, step: s) }
                }
                .padding(Theme.Size.cardPadding)
            }
            Hairline()
            HStack {
                if let guide = page.guide { Link("Full guide, with other ways", destination: guide).textRole(.value, color: Theme.Ink.link) }
                Spacer()
                Button(button, action: close).mainButton()
            }
            .padding(Theme.Size.cardPadding)
        }
        .frame(width: 560, height: 440)
        .background(Theme.cardPage)
    }
}

/// A numbered step with its commands, and what to replace in them.
private struct HelpStepRow: View {
    let number: Int
    let step: HelpStep

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
            Text(verbatim: "\(number)").textRole(.kind)
                .frame(width: Theme.Space.xl, height: Theme.Space.xl)
                .overlay(Circle().strokeBorder(Theme.controlBorder, lineWidth: 1.5))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                VStack(alignment: .leading, spacing: 2) {
                    NameText(step.title).textRole(.resultTitle).accessibilityLabel(Text(verbatim: "Step \(number). \(step.title)"))
                    if let text = step.text { NameText(text).textRole(.value, color: Theme.Ink.secondary) }
                }
                ForEach(step.commands) { c in
                    if let lead = c.lead { NameText(lead).textRole(.value, color: Theme.Ink.secondary) }
                    CommandRow(c.line)
                }
                ForEach(step.values) { v in
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                        Text(verbatim: v.example).textRole(.note, mono: true, color: Theme.Ink.primary).frame(width: 190, alignment: .leading)
                        NameText(v.meaning).textRole(.note).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
#endif
