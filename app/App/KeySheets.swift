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
                    case .exists, .invalid:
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
                                error = await model.createKey(kind: kind, label: label)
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

/// Step 2 of a delete: the owner must type the key's exact name before Delete works.
struct DeleteKeySheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let key: PhoneKey
    @State private var typed = ""
    @State private var working = false
    @State private var error: String?

    private var matches: Bool { KeyNames.confirmationMatches(typed: typed, name: key.raw) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("To delete this key, type its name:")
                    Text(key.raw).font(.title3.monospaced().weight(.semibold)).textSelection(.disabled)
                    TextField("Key name", text: $typed)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("\(key.label). The private key is destroyed and cannot be made again.")
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(Theme.danger)
                }
                Section {
                    Button(role: .destructive) {
                        working = true
                        Task {
                            error = await model.deleteKey(key)
                            working = false
                            if error == nil { dismiss() }
                        }
                    } label: {
                        if working { ProgressView() } else { Text("Delete \(key.raw)").frame(maxWidth: .infinity) }
                    }
                    .disabled(!matches || working)
                }
            }
            .navigationTitle("Delete key")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(working) }
            }
        }
        .interactiveDismissDisabled(working)
    }
}
