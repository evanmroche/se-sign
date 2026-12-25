#if os(macOS)
import AgentSignCore
import SwiftUI

/// How far the setup is. What is there decides, so a key that was made elsewhere counts too.
struct SetupProgress: Equatable {
    enum Step: Int, CaseIterable, Identifiable {
        case keys = 1, relay, sample
        var id: Self { self }
    }

    enum State: Equatable { case done, now, later, skipped }

    private(set) var states: [Step: State] = [:]
    /// The one step to do. nil: the setup is at its end.
    private(set) var current: Step?

    init(hasKeys: Bool, hasRelay: Bool, tried: Bool, skipped: Set<Step> = []) {
        for s in Step.allCases {
            let isDone = s == .keys ? hasKeys : s == .relay ? hasRelay : tried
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

/// The first start, for a person who does not know the app: what it does, what a key is, and what a
/// relay is, each in one line. Nothing is made before a click, and every step can wait.
struct SetupPage: View {
    @EnvironmentObject private var navigation: DeskNavigation
    @AppStorage(DeskSettings.setupKey) private var setsUp = false
    @AppStorage(DeskSettings.setupSkipKey(.keys)) private var skipsKeys = false
    @AppStorage(DeskSettings.setupSkipKey(.relay)) private var skipsRelay = false
    @AppStorage(DeskSettings.setupSkipKey(.sample)) private var skipsSample = false
    @AppStorage(DeskSettings.setupTriedKey) private var tried = false
    @AppStorage(DeskSettings.soundKey) private var sound = true
    @State private var asksForPassword = false
    @State private var sheet: KeyAction?
    let desk: DeskSnapshot
    let actions: DeskActions

    private var progress: SetupProgress {
        let skipped = [(SetupProgress.Step.keys, skipsKeys), (.relay, skipsRelay), (.sample, skipsSample)].filter(\.1).map(\.0)
        return SetupProgress(hasKeys: !desk.keys.isEmpty, hasRelay: !desk.relays.isEmpty, tried: tried, skipped: Set(skipped))
    }

    var body: some View {
        let p = progress
        DeskPage("Set up Agent Sign Desk") {
            NameText("Your agents ask. You approve with Touch ID or a YubiKey.").textRole(.value, color: Theme.Ink.secondary)
                .padding(.bottom, -Theme.Space.s)
            if p.current == nil { DeskGroup { end(p) } }
            DeskGroup {
                step(.keys, p) { keys }
                Hairline()
                step(.relay, p) { relay }
                Hairline()
                step(.sample, p) { sample }
            }
        }
        .alert("Make keys that the login password guards?", isPresented: $asksForPassword) {
            Button("Use the login password") { make(allowPassword: true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Anyone who knows the password can use them, for the whole life of the keys.")
        }
        .sheet(item: $sheet) { a in KeySheet(action: a, desk: desk, actions: actions) { sheet = nil } }
    }

    private func end(_ p: SetupProgress) -> some View {
        StatusHeader(p.isReady ? .ok : .off, p.isReady ? "This Mac is ready" : "That is all for now",
                     text: p.isReady ? "A card opens when an agent needs you. You can close this window."
                         : "This Mac still needs a key and a relay. To go on, choose Set up… in the menu bar.",
                     steps: [.init("Done", isMain: true) { setsUp = false }])
            .padding(Theme.Space.m)
    }

    // MARK: The steps

    private static let words: [SetupProgress.Step: (title: String, meaning: String)] = [
        .keys: ("Make or add keys", "Your keys sign SSH logins and git commits."),
        .relay: ("Pair a relay", "The relay is the program on your server that sends requests."),
        .sample: ("Try it", "See what a request looks like. The sample signs nothing."),
    ]

    private func step<More: View>(_ s: SetupProgress.Step, _ p: SetupProgress, @ViewBuilder more: () -> More) -> some View {
        let words = Self.words[s]!, state = p.states[s]!
        return SetupStep(number: s.rawValue, state: state, title: words.title, meaning: words.meaning, skip: { skip(s) }) { if state == .now { more() } }
    }

    private func skip(_ s: SetupProgress.Step) {
        switch s {
        case .keys: skipsKeys = true
        case .relay: skipsRelay = true
        case .sample: skipsSample = true
        }
    }

    @ViewBuilder private var relay: some View {
        if desk.keys.isEmpty {
            NameText("A pairing needs at least one key.").textRole(.value)
            Button("Go back to the keys") { skipsKeys = false }.prominent()
        } else {
            Text("On your server, run:").textRole(.value)
            CommandRow("sudo agent-sign pair")
            Text("Then paste the link that it shows.").textRole(.value)
            Button("Pair a relay…") { navigation.wantsPairing = true }.prominent()
        }
    }

    @ViewBuilder private var sample: some View {
        Toggle("Play a sound for a request", isOn: $sound).toggleStyle(.checkbox).tint(Theme.Fill.accent).textRole(.value)
        Button("Show a sample request") {
            actions.showSample()
            tried = true
        }
        .prominent()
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
        let another = yk.count > 1 ? "Two YubiKeys are plugged in. Leave only one in to use it." : yk.count == 0 ? "To use a YubiKey, plug it in." : nil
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
                : "This Mac has no Secure Enclave, so it uses the YubiKey."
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
    /// Always there: it is what a new person learns.
    let meaning: String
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
                    NameText(meaning).textRole(.value, color: Theme.Ink.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: spoken))
                // Beside the words, so that it does not look like one more way to do the step.
                .padding(.trailing, state == .now ? 60 : 0)
                .overlay(alignment: .topTrailing) {
                    if state == .now { Button("Skip", action: skip).controlSize(.small).accessibilityLabel("Skip this step") }
                }
                more
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(Theme.Space.m)
    }

    private var spoken: String {
        let word = state == .done ? ", done" : state == .skipped ? ", skipped" : ""
        return "Step \(number)\(word). \(title). \(meaning)"
    }

    @ViewBuilder private var mark: some View {
        switch state {
        case .done: Image(.approved).resizable().scaledToFit().foregroundStyle(Theme.Dot.ok)
        case .now: digit(Theme.Fill.onStrong).background(Theme.Fill.strong, in: Circle())
        case .later, .skipped: digit(Theme.Ink.secondary).overlay(Circle().strokeBorder(Theme.Dot.idle, lineWidth: 1.5))
        }
    }

    private func digit(_ color: Color) -> some View {
        Text(verbatim: "\(number)").textRole(.kind, color: color).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#endif
