import AgentSignCore
import SwiftUI

/// The keys that no server knows yet, with the steps for each one.
struct InstallKeysView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View { InstallKeysPage(keys: model.keyInstalls) }
}

struct InstallKeysPage: View {
    static let why = "Now install your new keys. Until then, logins fail."
    let keys: [KeyInstall]

    var body: some View {
        PageList(title: "Install the keys", isInline: true) {
            Section { ForEach(keys) { k in NavigationLink(value: Route.installKey(k.id)) { InstallRow(install: k) } } }
        }
    }
}

struct InstallRow: View {
    let install: KeyInstall
    var opens = false

    var body: some View {
        ListRow(lead: install.isDone ? .mark(.ok) : .symbol(HomeSnapshot.symbol(install.key.kind)), title: install.key.label,
                second: install.isDone ? (install.isOptional ? "Done" : "Installed") : install.place, opens: opens)
    }
}

/// The steps for one key.
struct InstallKeyView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let name: String

    var body: some View {
        if let k = model.keyInstalls.first(where: { $0.id == name }) {
            InstallKeyPage(install: k) { done in
                model.setInstalled([name], done)
                if done { dismiss() }
            }
        } else {
            EmptyPage(symbol: .key, words: PhoneText.keyIsGone)
        }
    }
}

struct InstallKeyPage: View {
    @Environment(\.openURL) private var openURL
    let install: KeyInstall
    let mark: (Bool) -> Void

    var body: some View {
        PageList(title: "Install a key", isInline: true) {
            BareSection {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    NameText(install.key.label).textRole(.act).accessibilityAddTraits(.isHeader)
                    NameText(install.why).textRole(.value, color: Theme.Ink.secondary)
                    ShareLink(item: install.share, preview: SharePreview(install.key.label)) {
                        Label(install.shareTitle, symbol: .share).textRole(.value, color: Theme.Ink.link).fontWeight(.medium).frame(minHeight: Theme.Size.hitArea)
                    }
                    .buttonStyle(PressStyle())
                }
            }
            Section { ForEach(Array(install.steps.enumerated()), id: \.offset) { step($0.element, $0.offset + 1) } }
            if install.isOptional {
                Section { NavigationLink(value: Route.serverSteps(2)) { ListRow(lead: .none, title: "All steps for SSH access") } }
            }
            BareSection { buttons }
        }
    }

    private func step(_ s: HelpStep, _ number: Int) -> some View {
        let url = number == 1 ? install.gitHub : nil
        return StepRow(number: number, step: s, button: url == nil ? nil : "Open GitHub here") { if let url { openURL(url) } }
    }

    private var buttons: some View {
        VStack(spacing: Theme.Space.s) {
            if install.isDone {
                SheetButton("This is not done", .neutral) { mark(false) }
            } else {
                SheetButton("I did this") { mark(true) }
                if install.isOptional { SheetButton("I do not need this key", .neutral) { mark(true) } }
            }
        }
    }
}
