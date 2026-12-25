import AgentSignCore
import SwiftUI

/// Makes one new signing key: the owner picks the kind and may type a label.
struct NewKeySheet: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        FitSheet("New key") {
            KeyForm(name: model.newKeyName) { kind, label in
                model.end(await model.makeKey(kind: kind, label: label))
            } cancel: {
                model.closeSheet()
            }
        }
    }
}

/// The owner must type the key's exact name before Delete works.
struct DeleteKeySheet: View {
    @EnvironmentObject private var model: AppModel
    let key: PhoneKey

    var body: some View {
        DeleteKeyForm(key: key, relays: model.engine.relays.map(\.name), refusal: model.deleteRefusal(key)) {
            model.end(await model.deleteKey(key, typed: $0))
        } close: {
            model.closeSheet()
        }
    }
}

struct DeleteKeyForm: View {
    let key: PhoneKey
    let relays: [String]
    let refusal: String?
    var typed = ""
    let delete: @MainActor (String) async -> String?
    let close: () -> Void

    var body: some View {
        let title = "Delete \(key.raw)?"
        FitSheet("Delete key") {
            if let refusal {
                VStack(alignment: .leading, spacing: Theme.Space.l) {
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        NameText(title).textRole(.act).accessibilityAddTraits(.isHeader)
                        NameText(refusal).textRole(.value, color: Theme.Ink.secondary)
                    }
                    SheetButton("Close", .neutral, action: close)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TypedConfirm(Words(.plain, title, KeyRules.deleteText(relays: relays)), field: "Type \(key.raw) to delete it", word: key.raw,
                             button: "Delete \(key.raw)", running: "Deleting", typed: typed, run: delete, cancel: close)
            }
        }
    }
}

struct ReplaceKeysSheet: View {
    @EnvironmentObject private var model: AppModel
    @State private var result: KeyRules.Replacement?
    @State private var only: [PhoneKey]?

    /// `only`: the keys that failed the last time, or one of them. Nil: all.
    init(only: [PhoneKey]?) { _only = State(initialValue: only) }

    var body: some View {
        let new = (result?.replaced ?? []).compactMap { PhoneKey(name: $0)?.label }
        ReplaceKeysForm(count: only?.count ?? model.keys.signing.count, result: result, keys: PublicKeyRow.all(model.keys).filter { new.contains($0.name) }) { typed in
            let out = await model.replaceKeys(only: only, typed: typed)
            if case .replaced(let r) = out { result = r }
            return out.problem
        } tryAgain: {
            only = result?.failed.map(\.key)
            result = nil
        } close: {
            model.closeSheet()
        }
    }
}

struct ReplaceKeysForm: View {
    let count: Int
    /// Nil: the owner is asked first.
    let result: KeyRules.Replacement?
    /// The new keys.
    let keys: [PublicKeyRow]
    let replace: @MainActor (String) async -> String?
    let tryAgain: () -> Void
    let close: () -> Void

    var body: some View {
        FitSheet("Replace all keys") {
            if let result {
                VStack(alignment: .leading, spacing: Theme.Space.l) {
                    ResultLine(.init(result.words))
                    if !keys.isEmpty { PublicKeyRows(keys: keys) }
                    VStack(spacing: Theme.Space.s) {
                        if !result.failed.isEmpty { SheetButton("Try again", action: tryAgain) }
                        SheetButton(result.failed.isEmpty ? "Done" : "Close", result.failed.isEmpty ? .primary : .neutral, action: close)
                    }
                }
            } else {
                TypedConfirm(Words(.plain, "Make \(count) new key\(count == 1 ? "" : "s")?",
                                   "The old keys stop working when the new ones are ready. Then install the new public keys on every server and on GitHub."),
                             field: "Type \(KeyRules.replaceWord) to go on", word: KeyRules.replaceWord, button: "Replace all keys",
                             running: "Making keys", run: replace, cancel: close)
            }
        }
        // The new keys must get to the servers, so a swipe does not close this by accident.
        .interactiveDismissDisabled(result != nil)
    }
}

private extension AppModel {
    /// Closes the sheet when the change is done, and returns what is wrong. After a canceled Face ID it stays.
    func end(_ out: KeyChanger.Outcome) -> String? {
        if out.problem == nil, out != .canceled { closeSheet() }
        return out.problem
    }
}
