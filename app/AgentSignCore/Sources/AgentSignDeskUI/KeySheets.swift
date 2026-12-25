#if os(macOS)
import AgentSignCore
import SwiftUI

/// Step 2 of a key change: type the key name (the button stays off until it matches), then
/// the YubiKey PIN when the change needs it, then the result.
struct KeyActionSheet: View {
    enum Stage { case name, pin, running, done }

    let action: KeyAction
    let actions: DeskActions
    let onClose: () -> Void
    @State private var typed = ""
    @State private var pin = ""
    @State private var stage: Stage
    @State private var result = ""

    init(action: KeyAction, actions: DeskActions, onClose: @escaping () -> Void) {
        self.action = action
        self.actions = actions
        self.onClose = onClose
        _stage = State(initialValue: action.needsTypedName ? .name : .pin)
    }

    private var nameMatches: Bool { KeyNames.confirmationMatches(typed: typed, name: action.keyName) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(action.title).font(.headline)
            switch stage {
            case .name:
                Text("To confirm, type the key name: \(action.keyName)")
                TextField(action.keyName, text: $typed)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .onSubmit { if nameMatches { next() } }
                buttons(action.needsPIN ? "Next" : action.button, enabled: nameMatches, destructive: !action.needsPIN) { next() }
            case .pin:
                Text(action.needsTypedName ? "Enter the YubiKey PIN." : "Enter the YubiKey PIN. Then touch the YubiKey when it blinks.")
                Text("The YubiKey locks after 3 wrong PINs.").font(.caption).foregroundStyle(.secondary)
                SecureField("YubiKey PIN", text: $pin)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if DeskKeyRules.isPlausiblePIN(pin) { run() } }
                buttons(action.button, enabled: DeskKeyRules.isPlausiblePIN(pin), destructive: action.isDestructive) { run() }
            case .running:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(action.runningText)
                }
            case .done:
                Text(verbatim: result)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Done") { onClose() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func buttons(_ title: String, enabled: Bool, destructive: Bool, _ go: @escaping () -> Void) -> some View {
        HStack {
            Spacer()
            Button("Cancel") { onClose() }.keyboardShortcut(.cancelAction)
            Button(title, role: destructive ? ButtonRole.destructive : nil) { go() }
                .keyboardShortcut(.defaultAction)
                .disabled(!enabled)
        }
    }

    private func next() {
        if action.needsPIN { stage = .pin } else { run() }
    }

    private func run() {
        let t = typed, p = pin
        pin = ""
        stage = .running
        Task { @MainActor in
            result = await actions.perform(action, t, p)
            stage = .done
        }
    }
}

/// A new Mac Secure Enclave key: the kind and an optional label make the name.
struct NewMacKeySheet: View {
    /// The names in use.
    let existing: [String]
    let actions: DeskActions
    let onClose: () -> Void
    @State private var kind: KeyKind = .login
    @State private var label = ""
    @State private var running = false
    @State private var result: String?

    private var name: Result<String, Error> {
        Result { try DeskKeyRules.newMacKeyName(kind: kind, label: label, existing: existing) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Mac key").font(.headline)
            Picker("Kind", selection: $kind) {
                ForEach(DeskKeyRules.macKinds, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            TextField("Label (optional), for example work", text: $label)
                .textFieldStyle(.roundedBorder)
            switch name {
            case .success(let n): Text("Name: \(n)").font(.system(.callout, design: .monospaced))
            case .failure(let e): Text(verbatim: "\(e)").font(.callout).foregroundStyle(Theme.danger)
            }
            Text("The key lives in this Mac's Secure Enclave and cannot leave it. Each signature needs Touch ID. Agent Sign sends the new key to every paired relay.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let result {
                Text(verbatim: result).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if running { ProgressView().controlSize(.small) }
                Spacer()
                if result == nil {
                    Button("Cancel") { onClose() }.keyboardShortcut(.cancelAction).disabled(running)
                    Button("Create") { create() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(running || (try? name.get()) == nil)
                } else {
                    Button("Done") { onClose() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func create() {
        running = true
        let k = kind, l = label
        Task { @MainActor in
            result = await actions.createMacKey(k, l)
            running = false
        }
    }
}
#endif
