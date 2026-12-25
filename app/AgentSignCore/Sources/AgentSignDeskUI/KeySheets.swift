#if os(macOS)
import AgentSignCore
import SwiftUI

/// The sheet of a key change: the question, the PIN when the change needs it, then how it ended. It
/// never tries a PIN twice by itself, and forgets the PIN before the try starts.
struct KeySheet: View {
    enum Stage: Equatable { case question, pin, running, end(KeyEnd) }

    private let action: KeyAction
    private let desk: DeskSnapshot
    private let actions: DeskActions
    private let close: () -> Void
    @State private var stage: Stage
    @State private var typed: String

    /// `stage`, `typed`: how it starts, for a sample.
    init(action: KeyAction, desk: DeskSnapshot, actions: DeskActions, stage: Stage = .question, typed: String = "", close: @escaping () -> Void) {
        self.action = action
        self.desk = desk
        self.actions = actions
        self.close = close
        _stage = State(initialValue: stage)
        _typed = State(initialValue: typed)
    }

    private var relays: [String] { desk.relays.map(\.name) }

    var body: some View {
        switch stage {
        case .question:
            question
        case .pin:
            DeskSheet(action.title(asks: true)) { PINForm(action: action, run: { run(pin: $0) }, cancel: close) }
        case .running:
            DeskSheet(action.title) {
                if desk.keyWork == .touch {
                    ResultLine(sheet: Words(.plain, "Touch the YubiKey"), symbol: .touchKey)
                } else {
                    ResultLine(sheet: Words(.busy, (desk.keyWork ?? action.work).text))
                }
                HStack {
                    Spacer()
                    Button("Cancel") {}.disabled(true)
                }
            }
        case .end(let end):
            DeskSheet(action.title) {
                SheetEnd(end.words, tryAgain: end.next == .nothing ? nil : again, close: close) {
                    // The way to the file that stops every change.
                    if !end.isGood, let path = desk.unreadableFile {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                            .padding(.leading, Theme.Size.sheetSymbol + Theme.Space.m)
                    }
                    if let key = end.publicKey { CopyKeyButton(publicKey: key).padding(.leading, Theme.Size.sheetSymbol + Theme.Space.m) }
                }
            }
        }
    }

    @ViewBuilder private var question: some View {
        let words = action.question
        if case .newMac = action {
            NewMacKeyForm(existing: desk.keys.map(\.name), make: { await actions.createMacKey($0, $1, $2) }, done: { stage = .end($0) }, cancel: close)
        } else if action.isDestructive {
            if desk.keys.count == 1, let last = KeyRules.lastKey(relays: relays) {
                // Nobody tried anything yet, so this is no bad end.
                DeskSheet(action.title, last) {
                    HStack {
                        Spacer()
                        Button("Close", action: close).mainButton()
                    }
                }
            } else {
                TypedConfirm(words, rows: rows, isDestructive: !action.needsPIN, field: action.typeLabel, word: action.keyName,
                             button: action.needsPIN ? "Next" : action.button, running: action.work.text, typed: typed, run: { text in
                    typed = text
                    if action.needsPIN { stage = .pin } else { run() }
                    return nil
                }, cancel: close)
                .modifier(SheetSize())
            }
        } else if desk.yubiKey.isEmpty, action.needsPIN {
            // Before the PIN: no PIN helps here.
            let slot = KeyNames.yubiKeySlot(named: action.keyName) ?? KeyNames.yubiKeySlots[0]
            DeskSheet(words.fact, "This YubiKey has no keys yet. Agent Sign cannot make the first one. Run this in Terminal, then come back here:") {
                CommandRow(DeskKeyRules.firstKeyCommand(slot))
                SheetButtons("Look again", run: { actions.readYubiKey() }, cancel: close)
            }
        } else if action.needsPIN {
            DeskSheet(words.fact, words.sentence) { PINForm(action: action, run: { run(pin: $0) }, cancel: close) }
        } else {
            DeskSheet(words.fact, words.sentence) { SheetButtons(action.button, run: { run() }, cancel: close) }
        }
    }

    private var rows: [CheckedRow] {
        guard case .deleteFromYubiKey(let n, let serial, let fingerprint) = action else { return [] }
        return [CheckedRow("YubiKey", "Serial \(serial)"), CheckedRow("Slot", KeyNames.yubiKeySlot(named: n)?.slot ?? "?"),
                CheckedRow("Fingerprint", fingerprint, mono: true)]
    }

    /// Back to the step that failed.
    private func again() {
        if action.needsPIN { stage = action.isDestructive ? .pin : .question } else { run() }
    }

    private func run(pin: String = "") {
        stage = .running
        Task { @MainActor in stage = .end(await actions.perform(action, typed, pin)) }
    }
}

private extension KeyAction {
    /// A delete still asks while it wants the PIN.
    func title(asks: Bool) -> String { asks ? question.fact : title }
}

/// The PIN of the YubiKey. The field is empty again as soon as the PIN goes out.
private struct PINForm: View {
    let action: KeyAction
    let run: (String) -> Void
    let cancel: () -> Void
    @State private var pin = ""

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                FormField("YubiKey PIN", text: $pin, isSecret: true)
                FieldNote(KeyAction.pinText)
            }
            SheetButtons(action.button, isDestructive: action.isDestructive, isReady: DeskKeyRules.isPlausiblePIN(pin), run: {
                let now = pin
                pin = ""
                run(now)
            }, cancel: cancel)
        }
    }
}

/// A new key of this Mac. When Touch ID cannot be used, it says why, and offers the login password.
struct NewMacKeyForm: View {
    /// The names in use.
    let existing: [String]
    let make: @MainActor (KeyKind, _ label: String, _ allowPassword: Bool) async -> KeyEnd
    let done: (KeyEnd) -> Void
    let cancel: () -> Void
    @State var kind = KeyKind.login
    @State var label = ""
    /// Why Touch ID cannot be used now.
    @State var noTouchID: String?
    @State private var isRunning = false

    var body: some View {
        DeskSheet("New Mac key") {
            if let why = noTouchID { choice(why) } else {
                KeyForm(DeskKeyRules.macKinds, kind: kind, label: label, name: name, make: { k, l in
                    (kind, label) = (k, l)
                    let end = await make(k, l, false)
                    return take(end)
                }, cancel: cancel)
            }
        }
    }

    private func name(_ kind: KeyKind, _ label: String) -> KeyRules.NewName {
        KeyRules.newName(kind: kind, label: label, existing: existing, prefix: KeyNames.macPrefix)
    }

    /// Returns what the form shows. It keeps its values.
    private func take(_ end: KeyEnd) -> String? {
        if end.isGood { done(end); return nil }
        noTouchID = end.next == .password ? end.words.sentence : nil
        return end.next == .password ? nil : end.words.sentence ?? end.words.fact
    }

    @ViewBuilder private func choice(_ why: String) -> some View {
        FactGroup([CheckedRow("Kind", kind.shortLabel), CheckedRow("Name", name(kind, label).name ?? "")])
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            NoticeNote(text: why)
            FieldNote("Or make a key that the login password guards. Anyone who knows the password can use it, for the whole life of the key.")
        }
        HStack(spacing: Theme.Space.s) {
            if isRunning { ProgressView().controlSize(.small) }
            Spacer(minLength: 0)
            Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
            Button("Use the login password") { again(allowPassword: true) }
            Button("Try again") { again(allowPassword: false) }.mainButton()
        }
        .disabled(isRunning)
    }

    private func again(allowPassword: Bool) {
        isRunning = true
        Task { @MainActor in
            let end = await make(kind, label, allowPassword)
            isRunning = false
            // Another reason than Touch ID stands here too: the form has no way back.
            if let problem = take(end) { done(KeyEnd(Words(.danger, end.words.fact, problem), next: .nothing)) }
        }
    }
}
#endif
