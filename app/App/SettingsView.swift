import AgentSignCore
import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @State private var removal = SettingsPage.Removal.none

    var body: some View {
        SettingsPage(page: SettingsModel(model.home()), hasDemo: model.openDemo != nil, links: .ofThisBuild, removal: removal) { a in
            switch a {
            case .openSettings: model.perform(.openSettings)
            case .setUpAgain: model.setUpAgain()
            case .tryDemo: model.openDemo?()
            case .replaceKeys: model.screens.show(.replaceKeys(nil))
            case .removeAll:
                removal = .runs
                Task {
                    let all = await model.engine.removeAll()
                    removal = .done(all.map { .init(relay: $0.relay.name, left: RelayPageModel.result($0.result, relay: $0.relay.name)) })
                }
            }
        }
    }
}

struct SettingsPage: View {
    enum Action { case openSettings, setUpAgain, tryDemo, replaceKeys, removeAll }

    /// The pages of the publisher. A build with no address has no row.
    struct Links {
        var privacy: URL?
        var support: URL?

        static var ofThisBuild: Links {
            func url(_ key: String) -> URL? {
                (Bundle.main.object(forInfoDictionaryKey: key) as? String).flatMap(URL.init).flatMap { $0.scheme == "https" ? $0 : nil }
            }
            return Links(privacy: url("AgentSignPrivacyURL"), support: url("AgentSignSupportURL"))
        }
    }

    enum Removal {
        struct Line: Identifiable {
            var relay: String
            /// What is left to do. Nil: nothing.
            var left: Words?
            var id: String { relay }
        }
        case none, runs, done([Line])
    }

    @AppStorage(Theme.showDetailsKey, store: UserDefaults.appGroup) private var showDetails = false
    let page: SettingsModel
    var hasDemo = false
    var links = Links()
    var removal = Removal.none
    @State var asks = false
    let act: (Action) -> Void

    var body: some View {
        PageList(title: "Settings") {
            Section {
                notice("Notifications", .notifications, page.notifications)
                notice("Time Sensitive", .timeSensitive, page.timeSensitive)
            } header: {
                ListHeader("Banners")
            }
            Section {
                Toggle(isOn: $showDetails) { Text("Always show details").textRole(.row) }.tint(Theme.Switch.on)
            } header: {
                ListHeader("Requests")
            } footer: {
                ListFooter("Opens every request with fingerprints, folders and the whole message. Warnings always show.")
            }
            Section {
                NavigationLink(value: Route.deviceName) { ListRow(lead: .none, title: "Name for relays", trailing: page.deviceName) }
                FactLineRow(FactLine(page.connectionKey.title, page.connectionKey.text ?? "", isBad: page.connectionKey.tone == .danger))
                ActionRow("Set up again") { act(.setUpAgain) }
            } header: {
                ListHeader("This iPhone")
            }
            Section {
                if hasDemo { Button { act(.tryDemo) } label: { ListRow(lead: .none, title: "Try the demo", opens: true) } }
                NavigationLink(value: Route.serverSetup) { ListRow(lead: .none, title: "Set up a server") }
                NavigationLink(value: Route.versions) { ListRow(lead: .none, title: "Versions", trailing: page.version) }
                if let u = links.privacy { outside("Privacy policy", u) }
                if let u = links.support { outside("Support", u) }
            } header: {
                ListHeader("About")
            }
            last
        }
        .modifier(RemoveQuestion(words: RelayPageModel.removeAllQuestion, isAsking: $asks) { act(.removeAll) })
    }

    /// iOS keeps these two, so both open its page.
    private func notice(_ title: String, _ symbol: Symbols, _ isOn: Bool?) -> some View {
        Button { act(.openSettings) } label: {
            ListRow(lead: .symbol(symbol), title: title, trailing: isOn.map { $0 ? "On" : "Off" }, opens: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func outside(_ title: String, _ url: URL) -> some View {
        Link(destination: url) {
            HStack {
                Text(verbatim: title).textRole(.row)
                Spacer(minLength: Theme.Space.s)
                Icon(.opensSafari, .accessory, color: Theme.Ink.secondary).accessibilityHidden(false).accessibilityLabel("Opens in Safari")
            }
        }
    }

    @ViewBuilder private var last: some View {
        if case .done(let lines) = removal {
            Section {
                ForEach(lines) { l in
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        ListRow(lead: .mark(l.left?.tone ?? .ok), title: l.relay, second: l.left.map { $0.sentence ?? $0.fact } ?? "Removed")
                        if let c = l.left?.command { CommandRow(c, isInRow: true) }
                    }
                }
            } header: {
                ListHeader("Removed from all relays")
            }
        }
        Section {
            if page.canReplaceKeys { ActionRow("Replace all keys…", isDestructive: true) { act(.replaceKeys) } }
            if case .runs = removal {
                ActionRow("Removing", isDestructive: true) {}.disabled(true)
            } else if page.hasRelays {
                ActionRow("Remove this iPhone from all relays…", isDestructive: true) { asks = true }
            }
        } footer: {
            ListFooter(SettingsModel.lastFooter)
        }
    }
}

struct DeviceNameView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        DeviceNamePage(typed: model.home().deviceName) { name in
            do { try Store.setDeviceName(name) } catch { return "\(error)" }
            model.objectWillChange.send()
            model.path.removeAll { $0 == .deviceName }
            return nil
        }
    }
}

struct DeviceNamePage: View {
    @State var typed: String
    @State private var problem: String?
    /// Returns what is wrong, or nil.
    let save: (String) -> String?

    var body: some View {
        FormPage(title: "Name for relays") {
            FormField("Name for relays", text: $typed)
            FieldNote(problem ?? SettingsModel.nameFooter, isError: problem != nil)
            SheetButton("Save", isReady: DeviceName.typed(typed) != nil) { problem = save(typed) }
        }
    }
}
