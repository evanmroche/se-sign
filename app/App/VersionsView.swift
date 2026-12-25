import AgentSignCore
import SwiftUI
import UIKit

/// What runs where, and where the update of this app is. The app installs nothing itself.
struct VersionsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VersionsPage(page: VersionsModel(model.home())) { model.perform($0) }
            .refreshable { await ask() }
            .task { await ask() }
    }

    private func ask() async {
        async let polls: Void = model.refresh()
        async let versions: Void = model.engine.syncPush()
        _ = await (polls, versions)
    }
}

struct VersionsPage: View {
    let page: VersionsModel
    let perform: (HomeStatus.Action) -> Void

    var body: some View {
        PageList(title: "Versions") {
            Section {
                StateRow(line: page.first).modifier(CopyVersion(text: page.whole))
                ForEach(page.facts) { FactLineRow($0) }
                if let b = page.button { ActionRow(b.title) { perform(b.action) } }
            } header: {
                ListHeader("This iPhone")
            } footer: {
                if let f = page.footer { ListFooter(f) }
            }
            if let title = page.stepsTitle {
                Section {
                    ForEach(Array(page.steps.enumerated()), id: \.offset) { n, s in
                        StepRow(number: n + 1, step: HelpStep(s.title, s.text), button: s.button?.title) { if let b = s.button { perform(b.action) } }
                    }
                } header: {
                    ListHeader(title)
                } footer: {
                    if let f = page.stepsFooter { ListFooter(f) }
                }
            }
            if !page.relays.isEmpty {
                Section {
                    ForEach(page.relays) { r in
                        ListRow(lead: .mark(r.tone), title: r.name, second: r.second, trailing: r.version?.text).modifier(CopyVersion(text: r.whole))
                    }
                } header: {
                    ListHeader("Relays")
                }
            }
            if !page.devices.isEmpty {
                Section {
                    ForEach(page.devices) { d in
                        ListRow(lead: .symbol(.mac), title: d.name.text, second: d.second, trailing: d.version?.text).modifier(CopyVersion(text: d.whole))
                    }
                } header: {
                    ListHeader("Other devices")
                }
            }
        }
    }
}

/// Touch and hold copies the version with its commit.
private struct CopyVersion: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        content
            .accessibilityElement(children: .combine)
            .contextMenu { if let text { Button("Copy version") { UIPasteboard.general.string = text } } }
    }
}
