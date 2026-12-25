import AgentSignCore
import SwiftUI

/// The pages that open over the home screen. `AppModel.path` holds the open ones.
enum Route: Hashable {
    /// A relay, by its rk.
    case relay(String)
    /// A key, by its raw name.
    case key(String)
    case hosts
    /// A trusted host, by its name (`HostsModel.Row.id`).
    case host(String)
    case renameHost(String)
    case history
    /// An entry of the history.
    case entry(UUID)
    /// The history of one relay, by its rk.
    case requests(String)
    case unexpected(Unexpected)
    case settings, deviceName, versions, serverSetup
    /// Every relay and its banners.
    case relays
    /// `Set up a server`, open at one of its pages.
    case serverSteps(Int)
    /// The keys that the owner puts on the servers and on GitHub, and the steps for one of them, by its raw name.
    case installKeys, installKey(String)

    /// The request that the owner did not expect.
    enum Unexpected: Hashable {
        case entry(UUID)
        /// From a card or an SSH access, which know only the request.
        case request(rk: String, rid: String)
    }
}

/// The one list of what each route shows.
struct RoutePage: View {
    let route: Route

    var body: some View {
        switch route {
        case .relay(let rk): RelayView(rk: rk)
        case .key(let name): KeyView(name: name)
        case .hosts: HostsView()
        case .host(let name): HostView(name: name)
        case .renameHost(let name): RenameHostView(name: name)
        case .history: HistoryView()
        case .entry(let id): EntryView(id: id)
        case .requests(let rk): HistoryView(rk: rk)
        case .unexpected(let which): UnexpectedView(which: which)
        case .settings: SettingsView()
        case .deviceName: DeviceNameView()
        case .versions: VersionsView()
        case .serverSetup: ServerSetupView()
        case .serverSteps(let page):
            ServerSetupPages(setup: ServerSetup(relay: AppModel.shared.engine.relays.first?.name, accessKey: Keys.sshLine(.sshCA)), shown: page)
        case .installKeys: InstallKeysView()
        case .installKey(let name): InstallKeyView(name: name)
        case .relays: RelaysView()
        }
    }
}
