import AgentSignCore
import SwiftUI
import UIKit

struct KeyView: View {
    @EnvironmentObject private var model: AppModel
    let name: String

    var body: some View {
        // The key can go while its page is open.
        if let page = model.keyPage(name, isNew: isNew) {
            KeyPage(page: page) { a in
                switch a {
                case .replace: model.screens.show(.replaceKeys(PhoneKey(name: name).map { [$0] }))
                case .delete: if let k = PhoneKey(name: name) { model.screens.show(.deleteKey(k)) }
                }
            }
        } else {
            EmptyPage(symbol: .key, words: Words(.plain, "This key is gone"))
        }
    }

    /// Made a moment ago, also in place of an old one: no server knows it yet.
    private var isNew: Bool {
        guard let made = model.keys.signing.first(where: { $0.key.raw == name })?.protection?.made else { return false }
        return Date().timeIntervalSince(made) < 600
    }
}

/// One key: does it work, its public half, and how it is protected.
struct KeyPage: View {
    enum Action { case replace, delete }

    let page: KeyPageModel
    let act: (Action) -> Void
    @State private var copies = 0
    @State private var copied = false

    var body: some View {
        PageList(title: page.title) {
            Section {
                StateRow(line: page.state)
                if page.canReplace { ActionRow("Replace…") { act(.replace) } }
            } footer: {
                if page.isNew { NameText(KeyPageModel.installFirst).textRole(.value) }
            }
            if let key = page.publicKey {
                Section {
                    ActionRow(copied ? "Copied" : "Copy public key", copied ? .copied : .copy) {
                        UIPasteboard.general.string = key
                        copies += 1
                    }
                    ShareLink(item: key) { ListRow(lead: .action(.share), title: "Share…") }
                    if let f = page.fingerprint { FactLineRow(FactLine("Fingerprint", f, mono: true)) }
                } header: {
                    ListHeader("Public key")
                } footer: {
                    ListFooter(page.footer)
                }
            }
            Section {
                ForEach(page.protection) { FactLineRow($0) }
            } header: {
                ListHeader("Protection")
            }
            if page.publicKey != nil {
                Section { ActionRow("Delete key…", isDestructive: true) { act(.delete) } }
            }
        }
        .task(id: copies) {
            guard copies > 0 else { return }
            copied = true
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }
}
