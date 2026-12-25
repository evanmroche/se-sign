import AgentSignCore
import SwiftUI

private extension ServerSetup {
    /// With the relay and the keys of this iPhone.
    @MainActor static func mine(_ model: AppModel) -> ServerSetup {
        let keys = [KeyKind.login: PhoneKey.login, .git: .git, .sshCA: .sshCA].compactMapValues(Keys.sshLine)
        // A build with no address says nothing about it.
        let source = (Bundle.main.object(forInfoDictionaryKey: "AgentSignSourceURL") as? String).flatMap(URL.init).flatMap { $0.scheme == "https" ? $0 : nil }
        return ServerSetup(relay: model.engine.relays.first?.name, keys: keys, source: source)
    }
}

struct ServerSetupView: View {
    @EnvironmentObject private var model: AppModel
    var body: some View { ServerSetupPage(setup: .mine(model)) }
}

struct ServerPageView: View {
    @EnvironmentObject private var model: AppModel
    let topic: ServerSetup.Topic
    var body: some View { ServerTopicPage(setup: .mine(model), topic: topic) }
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

    var body: some View {
        let page = setup.page(topic)
        PageList(title: "Set up a server", isInline: true) {
            BareSection {
                NameText(page.title).textRole(.act).accessibilityAddTraits(.isHeader)
            }
            Section { ForEach(Array(page.steps.enumerated()), id: \.offset) { StepRow(number: $0.offset + 1, step: $0.element) } }
            if let next = topic.next {
                Section { NavigationLink(value: Route.serverPage(next)) { ListRow(lead: .none, title: setup.page(next).title, second: setup.page(next).use) } } header: { ListHeader("Next") }
            }
        }
    }
}
