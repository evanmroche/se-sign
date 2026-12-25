import AgentSignCore
import SwiftUI

/// One relay: is it fine, and everything that the owner can do with it.
struct RelayView: View {
    @EnvironmentObject private var model: AppModel
    let rk: String

    var body: some View {
        // The time of the last answer counts.
        TimelineView(.periodic(from: .now, by: 1)) { t in
            if let page = model.relayPage(rk, in: model.home(at: t.date)) {
                RelayPage(page: page, isRemoving: model.engine.removing.contains(rk), act: act)
            }
        }
        .refreshable { await model.refresh() }
    }

    private func act(_ a: RelayPage.Action) {
        switch a {
        case .tryAgain: Task { await model.refresh() }
        case .sendKeys: Task { await model.engine.sendKeys(to: rk) }
        case .sendAddress: Task { await model.engine.sendAddress(rk: rk) }
        case .openSettings: model.perform(.openSettings)
        case .turnBannersOn: Task { await model.askBanners(rk: rk) }
        case .turnBannersOff: Task { await model.setBanners(false, rk: rk) }
        case .remove: Task { if let r = Store.relay(rk: rk) { await model.remove(r) } }
        }
    }
}

struct RelayPage: View {
    enum Action { case tryAgain, sendKeys, sendAddress, openSettings, turnBannersOn, turnBannersOff, remove }
    enum Question { case remove, bannersOff }

    let page: RelayPageModel
    var isRemoving = false
    /// The question that is open.
    @State var asks: Question?
    let act: (Action) -> Void

    var body: some View {
        PageList(title: page.name) {
            status
            Section {
                ForEach(page.facts) { FactLineRow($0) }
            } header: {
                ListHeader("Details")
            }
            Section {
                NavigationLink(value: Route.requests(page.rk)) {
                    ListRow(lead: .symbol(.requests), title: page.requestsTitle, trailing: "\(page.requestsToday)")
                }
            } header: {
                ListHeader("Requests today")
            }
            Section { ActionRow("Send keys again") { act(.sendKeys) } }.disabled(isRemoving)
            Section {
                if isRemoving {
                    HStack(spacing: Theme.Space.s) {
                        ProgressView()
                        Text("Removing").textRole(.row, color: Theme.Ink.secondary)
                    }
                } else {
                    ActionRow("Remove \(page.name)…", isDestructive: true) { asks = .remove }
                }
            }
        }
        .modifier(RemoveQuestion(words: RelayPageModel.removeQuestion(page.name), isAsking: asking(.remove)) { act(.remove) })
        .modifier(RemoveQuestion(words: RelayPageModel.bannersOffQuestion(page.name), button: "Turn off", isAsking: asking(.bannersOff)) { act(.turnBannersOff) })
    }

    private func asking(_ q: Question) -> Binding<Bool> { Binding(get: { asks == q }, set: { if !$0, asks == q { asks = nil } }) }

    @ViewBuilder private var status: some View {
        Section {
            // It takes up to 8 seconds, and the button is at the end of the page.
            StateRow(line: isRemoving ? StateLine(.busy, "Removing") : page.connection)
            StateRow(line: page.keyList)
            if let v = page.version { StateRow(line: v) }
            if page.hasTrouble, !isRemoving { ActionRow("Try again") { act(.tryAgain) } }
        } footer: {
            if let f = page.footer { ListFooter(f) }
        }
        .disabled(isRemoving)
        Section {
            if page.hasBannerPage {
                NavigationLink(value: Route.failingBanners(page.rk)) { StateRow(line: page.banners) }
            } else {
                StateRow(line: page.banners)
            }
            switch isRemoving ? nil : page.bannerAction {
            case .turnOn?: ActionRow("Turn on…") { act(.turnBannersOn) }
            case .askToTurnOff?: ActionRow("Turn off…") { asks = .bannersOff }
            case .sendAddress?: ActionRow("Send now") { act(.sendAddress) }
            case .openSettings?: ActionRow(CardText.turnOnInSettings) { act(.openSettings) }
            case nil: EmptyView()
            }
        } footer: {
            if let f = page.bannerFooter { ListFooter(f) }
        }
        .disabled(isRemoving)
    }
}

struct FailingBannersView: View {
    @EnvironmentObject private var model: AppModel
    let rk: String

    var body: some View {
        FailingBannersPage(relay: model.engine.relays.first { $0.rk == rk }?.name ?? "the relay") { Task { await model.engine.sendAddress(rk: rk) } }
    }
}

/// What to do when the last banner did not go out.
struct FailingBannersPage: View {
    let relay: String
    let sendAddress: () -> Void

    var body: some View {
        let steps = RelayPageModel.failingHelp(relay)
        PageList(title: "Banners", isInline: true) {
            BareSection {
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    NameText("The last banner did not go out").textRole(.act).accessibilityAddTraits(.isHeader)
                    NameText("\(relay) could not send it. Requests still show in this app.").textRole(.value, color: Theme.Ink.secondary)
                }
            }
            Section {
                ForEach(Array(steps.enumerated()), id: \.offset) { n, s in
                    StepRow(number: n + 1, step: s, button: n == steps.count - 1 ? "Send now" : nil, action: sendAddress)
                }
            }
        }
    }
}

/// Asks before something goes away.
struct RemoveQuestion: ViewModifier {
    let words: Words
    var button = "Remove"
    @Binding var isAsking: Bool
    let remove: () -> Void

    func body(content: Content) -> some View {
        content.alert(Text(verbatim: words.fact), isPresented: $isAsking) {
            Button(button, role: .destructive, action: remove)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(verbatim: words.sentence ?? "")
        }
    }
}

/// Every relay with the state of its banners, when the status of the home screen is about all of them.
struct RelaysView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let home = model.home()
        PageList(title: "Relays") {
            Section {
                ForEach(home.relays) { r in
                    if let page = model.relayPage(r.id, in: home) {
                        NavigationLink(value: Route.relay(r.id)) { ListRow(lead: .mark(page.banners.tone), title: page.name, second: page.banners.text) }
                    }
                }
            } header: {
                ListHeader("Banners")
            }
        }
    }
}
