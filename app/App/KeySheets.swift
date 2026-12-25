import AgentSignCore
import SwiftUI

/// Makes one new signing key: the owner picks the kind and may type a label.
struct NewKeySheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var kind: KeyKind = .login
    @State private var label = ""
    @State private var working = false
    @State private var error: String?

    private var result: KeyRules.NewName { model.newKeyName(kind: kind, label: label) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Kind", selection: $kind) {
                        ForEach(KeyKind.allCases, id: \.self) { k in
                            Text(k.label).tag(k)
                        }
                    }
                    TextField("Label (optional), for example work", text: $label)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("The key is made in the Secure Enclave. Its private key never leaves this iPhone. The paired relays get its public key.")
                }
                Section {
                    switch result {
                    case .ok(let name):
                        LabeledContent("Name") { Text(name).font(.body.monospaced()) }
                    case .needsLabel:
                        Text(result.text).font(.footnote).foregroundStyle(.secondary)
                    default:
                        Label(result.text, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(Theme.danger)
                    }
                    if let error {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(Theme.danger)
                    }
                }
            }
            .navigationTitle("New key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(working) }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("Create") {
                            working = true
                            Task {
                                error = (await model.makeKey(kind: kind, label: label)).problem
                                working = false
                                if error == nil { dismiss() }
                            }
                        }
                        .disabled(result.name == nil)
                    }
                }
            }
        }
        .interactiveDismissDisabled(working)
    }
}

/// The owner must type the key's exact name before Delete works.
struct DeleteKeySheet: View {
    @EnvironmentObject var model: AppModel
    let key: PhoneKey

    var body: some View {
        if let why = model.deleteRefusal(key) {
            VStack(spacing: 16) {
                Text(why).font(.subheadline)
                Button("Close") { model.closeSheet() }
            }
            .padding(20)
        } else {
            TypedSheet(title: "Delete \(key.raw)?", text: KeyRules.deleteText(relays: model.engine.relays.map(\.name)),
                       field: "Type \(key.raw) to delete it", word: key.raw, button: "Delete \(key.raw)") {
                await model.deleteKey(key, typed: $0)
            }
        }
    }
}

struct ReplaceKeysSheet: View {
    @EnvironmentObject var model: AppModel
    /// The keys that failed the last time. Nil: all.
    let only: [PhoneKey]?

    var body: some View {
        TypedSheet(title: "Make \(only?.count ?? model.keys.signing.count) new keys?",
                   text: "The old keys stop working when the new ones are ready. Then install the new public keys on every server and on GitHub.",
                   field: "Type \(KeyRules.replaceWord) to go on", word: KeyRules.replaceWord, button: "Replace keys") {
            await model.replaceKeys(only: only, typed: $0)
        }
    }
}

/// A step that destroys something, behind a word that the owner types.
private struct TypedSheet: View {
    @EnvironmentObject var model: AppModel
    let title, text, field, word, button: String
    let action: (String) async -> KeyChanger.Outcome
    @State private var typed = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(text)
                    TextField(field, text: $typed)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text(field)
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(Theme.danger)
                }
                Section {
                    Button(role: .destructive) {
                        working = true
                        Task {
                            let out = await action(typed)
                            working = false
                            error = out.problem
                            if error == nil, out != .canceled { model.closeSheet() }
                        }
                    } label: {
                        if working { ProgressView() } else { Text(button).frame(maxWidth: .infinity) }
                    }
                    .disabled(!KeyNames.confirmationMatches(typed: typed, name: word) || working)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.closeSheet() }.disabled(working) }
            }
        }
        .interactiveDismissDisabled(working)
    }
}
