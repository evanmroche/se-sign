import AgentSignCore
import SwiftUI

/// The demo: what a request looks like, for a person with no relay. It is open to everybody.
struct DemoView: View {
    static let stopped = "The demo ended because a real request came."

    @EnvironmentObject var model: AppModel
    @State private var isWaiting = false

    var body: some View {
        DemoPage(banner: DemoPage.Banner(model.notices, isWaiting: isWaiting), open: { model.showDemo($0) }, end: { model.endDemo() },
                 showBanner: { isWaiting = true }, allow: { model.perform(.allowNotifications) }, openSettings: { model.perform(.openSettings) })
            .task(id: isWaiting) {
                guard isWaiting else { return }
                DemoBanner.show()
                // The row comes back when the banner was there.
                try? await Task.sleep(for: .seconds(DemoBanner.delay + 1))
                isWaiting = false
            }
    }
}

struct DemoPage: View {
    enum Banner {
        case ready, waiting
        /// iOS did not say yet.
        case unknown
        case notAsked, off

        init(_ s: NoticeSettings?, isWaiting: Bool) {
            switch s?.permission {
            case nil: self = .unknown
            case .notAsked?: self = .notAsked
            case .denied?: self = .off
            case .allowed?: self = s?.banners == false ? .off : isWaiting ? .waiting : .ready
            }
        }
    }

    let banner: Banner
    var open: (DemoExample) -> Void = { _ in }
    var end: () -> Void = {}
    var showBanner: () -> Void = {}
    var allow: () -> Void = {}
    var openSettings: () -> Void = {}

    var body: some View {
        VStack(spacing: 0) {
            DemoBand("Nothing here is real")
            NavigationStack {
                List {
                    Section {
                        NameText("See how requests look. The demo has no keys. It signs nothing and sends nothing.")
                            .textRole(.row, color: Theme.Ink.secondary)
                            .listRowBackground(Color.clear)
                            // At the edge, the round corner of the row would cut the text.
                            .listRowInsets(EdgeInsets(top: 0, leading: Theme.Space.xs, bottom: 0, trailing: Theme.Space.xs))
                    }
                    Section {
                        ForEach(DemoExample.allCases) { e in
                            Button { open(e) } label: {
                                ListRow(lead: e.second == nil ? .symbol(e.symbol) : .mark(.danger), title: e.title, second: e.second, opens: true)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("demo.\(e.id)")
                        }
                    }
                    Section { bannerRow } footer: { bannerFooter }
                }
                .listStyle(.insetGrouped)
                .listSectionSpacing(Theme.Space.xl)
                .contentMargins(.top, 0, for: .scrollContent)
                .navigationTitle("Demo")
                .navigationBarTitleDisplayMode(.large)
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("End demo", action: end) } }
            }
        }
        .background(Theme.background)
    }

    @ViewBuilder private var bannerRow: some View {
        if banner == .waiting {
            ListRow(lead: .symbol(.notifications), title: "Lock this iPhone now", second: "A sample banner comes in 5 seconds.")
                .accessibilityElement(children: .combine)
        } else {
            Button(action: showBanner) { ListRow(lead: .action(.notifications), title: "Show me a banner") }
                .disabled(banner != .ready)
                .opacity(banner == .ready ? 1 : Theme.Opacity.notReady)
        }
    }

    @ViewBuilder private var bannerFooter: some View {
        if banner == .notAsked || banner == .off {
            VStack(alignment: .leading, spacing: 0) {
                NameText("Notifications are off, so no banner can show.").textRole(.note)
                Button(action: banner == .off ? openSettings : allow) {
                    Text(verbatim: banner == .off ? CardText.turnOnInSettings : "Allow notifications")
                        .textRole(.value, color: Theme.Ink.link).fontWeight(.medium).frame(minHeight: Theme.Size.hitArea)
                }
                .buttonStyle(PressStyle())
            }
        }
    }
}

/// A card of the demo in a sheet.
struct DemoSheet: View {
    let run: DemoRun
    var room: CGFloat = CardSheetPage<EmptyView>.largest
    var end: () -> Void = {}
    var close: () -> Void = {}

    var body: some View {
        CardSheetPage(room: room, gap: Theme.Space.xs, close: close) { space, fit in DemoCard(run, space: space, end: end, onHeight: fit) }
    }
}

extension AppModel {
    /// From a button, or from a tap on the sample banner.
    func startDemo() {
        guard !showsDemo else { return }
        demoWasStopped = false
        showsDemo = true
        // A request that waits already is more important.
        stopDemo(for: engine.waiting)
    }

    func showDemo(_ e: DemoExample) {
        screens.show(.demo(DemoRun(e, showDetails: UserDefaults.appGroup.bool(forKey: Theme.showDetailsKey))))
    }

    func endDemo() {
        guard showsDemo else { return }
        showsDemo = false
        screens.close(AppSheet.demo)
        DemoBanner.remove()
        Task { await checkNotices() }
    }

    /// A real request ends the demo at once. It does not open by itself.
    func stopDemo(for waiting: WaitingList) {
        guard showsDemo, !waiting.open.isEmpty else { return }
        endDemo()
        path = []
        demoWasStopped = true
    }
}
