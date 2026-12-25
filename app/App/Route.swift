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
    case history
    /// An entry of the history.
    case entry(UUID)
    /// The history of one relay, by its rk.
    case requests(String)
    case unexpected(Unexpected)
    case settings, deviceName, versions
    /// The list of the pages, and one of them.
    case serverSetup, serverPage(ServerSetup.Topic)
    /// Why a banner of this relay did not go out, by its rk.
    case failingBanners(String)
    /// Every relay and its banners.
    case relays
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
        case .history: HistoryView()
        case .entry(let id): EntryView(id: id)
        case .requests(let rk): HistoryView(rk: rk)
        case .unexpected(let which): UnexpectedView(which: which)
        case .settings: SettingsView()
        case .deviceName: DeviceNameView()
        case .versions: VersionsView()
        case .serverSetup: ServerSetupPage()
        case .serverPage(let topic): ServerPageView(topic: topic)
        case .failingBanners(let rk): FailingBannersView(rk: rk)
        case .installKeys: InstallKeysView()
        case .installKey(let name): InstallKeyView(name: name)
        case .relays: RelaysView()
        }
    }
}
