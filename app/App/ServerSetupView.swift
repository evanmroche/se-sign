import AgentSignCore
import SwiftUI

private extension ServerSetup {
    /// With the relay and the key of this iPhone.
    @MainActor static func mine(_ model: AppModel) -> ServerSetup {
        ServerSetup(relay: model.engine.relays.first?.name, accessKey: Keys.sshLine(.sshCA))
    }
}

struct ServerSetupView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View { ServerSetupPage(setup: .mine(model)) }
}

struct ServerPageView: View {
    @EnvironmentObject private var model: AppModel
    let topic: ServerSetup.Topic
    var body: some View { ServerTopicPage(setup: .mine(model), topic: topic) { model.path.append(.installKeys) } }
}

/// `Set up a server`: the list of the three pages.
struct ServerSetupPage: View {
    let setup: ServerSetup

    var body: some View {
        PageList(title: "Set up a server") {
            Section {
                ForEach(Array(setup.pages.enumerated()), id: \.offset) { n, p in
                    NavigationLink(value: Route.serverPage(p.topic)) { ListRow(lead: .symbol(Self.symbol(p.topic)), title: "\(n + 1). \(p.title)", second: p.use) }
                }
            }
        }
    }

    private static func symbol(_ t: ServerSetup.Topic) -> Symbols {
        switch t {
        case .relay: return .relay
        case .keys: return .key
        case .access: return .access
        }
    }
}

/// One of the pages, with a link to the next one.
struct ServerTopicPage: View {
    let setup: ServerSetup
    let topic: ServerSetup.Topic
    var showKeys: () -> Void = {}

    var body: some View {
        let page = setup.page(topic)
        PageList(title: "Set up a server", isInline: true) {
            BareSection {
                NameText(page.title).textRole(.act).accessibilityAddTraits(.isHeader)
            }
            Section {
                ForEach(Array(page.steps.enumerated()), id: \.offset) { n, s in
                    StepRow(number: n + 1, step: s, button: s == ServerSetup.installKeys ? "Show the steps" : nil, action: showKeys)
                }
            }
            if let next = topic.next {
                Section { NavigationLink(value: Route.serverPage(next)) { ListRow(lead: .none, title: setup.page(next).title, second: setup.page(next).use) } } header: { ListHeader("Next") }
            }
        }
    }
}
