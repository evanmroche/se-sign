import AgentSignCore
import SwiftUI

/// The bar and the padding of a sheet with a form.
struct FormSheet<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack {
            FormPage(title: title) { content }
        }
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.background)
    }
}

/// Makes one new signing key: the owner picks the kind and may type a label.
struct NewKeySheet: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        FormSheet(title: "New key") {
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
        FormSheet(title: "Delete key") {
            if let refusal {
                NameText(title).textRole(.act).accessibilityAddTraits(.isHeader)
                NameText(refusal).textRole(.value, color: Theme.Ink.secondary)
                SheetButton("Close", .neutral, action: close)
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
        ReplaceKeysForm(count: only?.count ?? model.keys.signing.count, result: result,
                        keys: (result?.replaced ?? []).compactMap { PhoneKey(name: $0) }.compactMap { k in Keys.sshLine(k).map { .init(key: k, line: $0) } }) { typed in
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
    let keys: [ShareKeyRows.Key]
    let replace: @MainActor (String) async -> String?
    let tryAgain: () -> Void
    let close: () -> Void

    var body: some View {
        FormSheet(title: "Replace all keys") {
            if let result {
                ProblemHeader(words: result.words)
                if !keys.isEmpty { ShareKeyRows(keys: keys) }
                if result.failed.isEmpty {
                    SheetButton("Done", action: close)
                } else {
                    SheetButton("Try again", action: tryAgain)
                    SheetButton("Close", .neutral, action: close)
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

/// How a change of the keys ended.
private struct ProblemHeader: View {
    let words: Words

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
            Image(words.tone == .ok ? .approved : .danger).textRole(.act, color: words.tone.dot).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                NameText(words.fact).textRole(.act).accessibilityAddTraits(.isHeader)
                if let s = words.sentence { NameText(s).textRole(.value, color: Theme.Ink.secondary) }
            }
        }
    }
}

/// Where each public key goes. A tap opens the share sheet.
struct ShareKeyRows: View {
    struct Key: Identifiable {
        var key: PhoneKey
        /// The line for authorized_keys.
        var line: String
        var id: String { key.raw }
    }

    let keys: [Key]

    var body: some View {
        VStack(spacing: 0) {
            ForEach(keys) { k in
                if k.id != keys.first?.id { Hairline(inset: Theme.Space.l) }
                ShareLink(item: k.line) {
                    HStack(spacing: Theme.Space.m) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: k.key.label).textRole(.row)
                            NameText(Self.place(k.key.kind)).textRole(.note)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(.share).textRole(.row, color: Theme.Ink.link)
                    }
                    .padding(.horizontal, Theme.Space.l)
                    .padding(.vertical, Theme.rowPadding.top)
                    .frame(minHeight: Theme.Size.hitArea)
                }
                .buttonStyle(PressStyle())
            }
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
    }

    static func place(_ kind: KeyKind?) -> String {
        switch kind {
        case .login?, nil: return "In ~/.ssh/authorized_keys on each server"
        case .git?: return "On GitHub, as a signing key"
        case .sshCA?: return "As cert-authority on each server"
        }
    }
}

private extension AppModel {
    /// Closes the sheet when the change is done, and returns what is wrong. After a canceled Face ID it stays.
    func end(_ out: KeyChanger.Outcome) -> String? {
        if out.problem == nil, out != .canceled { closeSheet() }
        return out.problem
    }
}
