import AgentSignCore
import SwiftUI
import UIKit

struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @State private var showPaste = false
    @State private var pasted = ""
    @State private var removing: Relay?
    /// Shared with the notification card through the App Group. Off by default.
    @AppStorage(Theme.showDetailsKey, store: UserDefaults.appGroup) private var showDetails = false

    var body: some View {
        NavigationStack(path: $model.path) {
            // Around the list: inside of it, a section in a TimelineView becomes one row.
            TimelineView(.periodic(from: .now, by: 1)) { t in
                let home = model.home(at: t.date)
                List {
                    Section { statusHeader(home) }
                    waitingSection(home)
                    relaysSection(home)
                    keysSection
                    hostsSection
                    historySection
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("Agent Sign")
            .navigationDestination(for: Route.self) { RoutePage(route: $0) }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { DetailsToggle(on: $showDetails) }
            }
            .refreshable { await model.refresh() }
            .sheet(item: Binding(get: { model.screens.sheet }, set: { if $0 == nil { model.closeSheet() } }),
                   onDismiss: { model.screens.closed() }) { s in
                switch s {
                case .card(let c, _): CardSheet(controller: c)
                case .pair(let link): PairSheet(link: link).presentationDetents([.medium, .large])
                case .banners(let relay, let offer): BannerSheet(relay: relay, offer: offer).presentationDetents([.medium, .large])
                case .newKey: NewKeySheet()
                case .deleteKey(let k): DeleteKeySheet(key: k).presentationDetents([.medium, .large])
                case .replaceKeys(let only): ReplaceKeysSheet(only: only).presentationDetents([.medium, .large])
                }
            }
            .alert("Paste a pairing link", isPresented: $showPaste) {
                TextField("agentsign://pair?...", text: $pasted).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Continue") {
                    if let u = URL(string: pasted.trimmingCharacters(in: .whitespacesAndNewlines)) { model.openLink(u) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Run `sudo agent-sign pair` on the relay host. Scan its QR code with the Camera, or paste the link here.")
            }
            .confirmationDialog(removing.map { RelayPageModel.removeQuestion($0.name).fact } ?? "", isPresented: Binding(
                get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { r in
                Button("Remove", role: .destructive) { Task { await model.remove(r) } }
                Button("Cancel", role: .cancel) {}
            } message: { r in
                Text(RelayPageModel.removeQuestion(r.name).sentence ?? "")
            }
            .alert(model.screens.notice?.words.fact ?? "", isPresented: Binding(
                get: { model.screens.notice != nil }, set: { if !$0 { model.screens.noticeClosed() } }), presenting: model.screens.notice) { n in
                if let b = n.button { Button(b.title) { model.perform(b.action) } }
                Button("Close", role: .cancel) {}
            } message: { n in
                Text([n.words.sentence, n.words.command].compactMap { $0 }.joined(separator: "\n"))
            }
        }
        .tint(Theme.accent)
    }

    // MARK: Status

    private func statusHeader(_ home: HomeSnapshot) -> some View {
        let status = home.status
        return HStack(alignment: .top, spacing: 14) {
            AppTile(size: 44)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    if let mark = StatusMark.Level(status.tone) { StatusMark(mark, in: .title) }
                    Text(status.title).font(.title3.weight(.semibold))
                }
                Text(home.statusLine).font(.footnote).foregroundStyle(.secondary)
                if let text = status.text { Text(text).font(.footnote).foregroundStyle(.secondary) }
                ForEach(status.buttons, id: \.title) { b in
                    // The demo and the pages of a relay and a key are not here yet.
                    if ![.tryDemo, .updateHelp, .showVersions].contains(b.action) {
                        Button(b.title) { act(b.action) }.font(.footnote.weight(.semibold)).buttonStyle(.borderless)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func act(_ action: HomeStatus.Action) {
        if action == .pair { paste() } else { model.perform(action) }
    }

    private func paste() {
        pasted = ""
        showPaste = true
    }

    // MARK: Waiting

    private func waitingSection(_ home: HomeSnapshot) -> some View {
        Section {
            if let text = home.waitingText { Text(text).foregroundStyle(.secondary) }
            ForEach(home.waitingRows) { row in
                Button {
                    if let r = model.engine.waiting.open.first(where: { $0.id == row.id }) { model.open(r) }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: row.symbol).foregroundStyle(.secondary).frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(row.act).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            Text(row.second).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !row.hasEnded, let mark = StatusMark.Level(row.tone) { StatusMark(mark) }
                        Text(row.trailing).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
                .disabled(row.hasEnded)
                .accessibilityLabel(row.spoken)
            }
            ForEach(home.accessRows) { a in
                LabeledContent {
                    Text(a.left)
                } label: {
                    Text(a.title)
                    Text(a.second)
                }
            }
        } header: {
            Text("Waiting")
        } footer: {
            if let f = home.accessFooter { Text([f.sentence ?? f.fact, f.command].compactMap { $0 }.joined(separator: "\n")) }
        }
    }

    // MARK: Relays

    private func relaysSection(_ home: HomeSnapshot) -> some View {
        Section {
            ForEach(home.relays) { r in
                if let page = model.relayPage(r.id, in: home), let row = home.relayRows.first(where: { $0.id == r.id }) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        if let mark = StatusMark.Level(row.tone) { StatusMark(mark) }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.name).font(.subheadline.weight(.semibold))
                            Text(row.text).font(.caption).foregroundStyle(.secondary)
                            if showDetails {
                                ForEach([page.connection, page.keyList, page.banners] + [page.version].compactMap { $0 }, id: \.title) { l in
                                    Text([l.title, l.text].compactMap { $0 }.joined(separator: ": ")).font(.caption).foregroundStyle(.secondary)
                                }
                                ForEach(page.facts) { f in
                                    Text("\(f.label): \(f.value)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .contextMenu {
                        Button { Task { await model.engine.sendKeys(to: r.id) } } label: {
                            Label("Send keys again", systemImage: "arrow.triangle.2.circlepath")
                        }
                        switch page.bannerAction {
                        case .turnOn?: Button("Turn on banners") { Task { await model.setBanners(true, rk: r.id) } }
                        case .askToTurnOff?: Button("Turn off banners") { Task { await model.setBanners(false, rk: r.id) } }
                        case .sendAddress?: Button("Send the push address now") { Task { await model.engine.sendAddress(rk: r.id) } }
                        case .openSettings?: Button("Turn on in Settings") { model.perform(.openSettings) }
                        case nil: EmptyView()
                        }
                    }
                    .swipeActions(allowsFullSwipe: false) {
                        // Not role .destructive: the row stays until the owner says yes.
                        Button("Remove") { removing = r.relay }.tint(Theme.danger)
                    }
                }
            }
            Button { paste() } label: { Label("Pair a relay", systemImage: "plus") }
        } header: {
            Text("Relays\(model.engine.relays.isEmpty ? "" : " (\(model.engine.relays.count))")")
        }
    }

    // MARK: Keys

    private var keysSection: some View {
        Section {
            ForEach(model.keys.rows) { e in
                let k = e.key
                KeyRow(entry: e, showDetails: showDetails) { requestDelete(k) }
                    .swipeActions(allowsFullSwipe: false) {
                        // Not role .destructive: the row stays until the owner types the name.
                        if e.state != .missing { Button { requestDelete(k) } label: { Label("Delete", systemImage: "trash") }.tint(Theme.danger) }
                    }
            }
            if model.keys.isReady {
                Button { model.screens.show(.newKey) } label: { Label("New key…", systemImage: "plus") }
                Button("Replace all keys…", role: .destructive) { model.screens.show(.replaceKeys(nil)) }
            }
        } header: {
            Text("Keys\(model.keys.signing.isEmpty ? "" : " (\(model.keys.signing.count))")")
        } footer: {
            Text("Tap a key to copy its public key line. Private keys never leave the Secure Enclave.")
        }
    }

    private func requestDelete(_ k: PhoneKey) { model.screens.show(.deleteKey(k)) }

    // MARK: Hosts

    private var hostsSection: some View {
        Section {
            let hosts = Store.hosts, list = HostsModel(hosts)
            if list.rows.isEmpty { Text(HostsModel.empty.sentence ?? "").font(.footnote).foregroundStyle(.secondary) }
            ForEach(list.rows) { row in
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name).font(.subheadline.weight(.semibold))
                    Text(row.second).font(.caption).foregroundStyle(.secondary)
                    if showDetails {
                        ForEach(row.fingerprints, id: \.self) { Text($0).font(.caption2.monospaced()).foregroundStyle(.secondary) }
                    }
                }
                .swipeActions(allowsFullSwipe: false) { Button("Remove") { model.removeHosts(row.fingerprints) }.tint(Theme.danger) }
            }
        } header: {
            Text("Trusted hosts")
        }
    }

    // MARK: History

    private var historySection: some View {
        Section {
            let history = Store.entries
            DisclosureGroup("History (\(history.count))") {
                ForEach(history) { e in
                    let line = CardText.history(e)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(line.title).font(.caption)
                        if let second = line.second { Text(second).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
            }
        }
    }

}

struct KeyRow: View {
    let entry: PhoneKeys.Entry
    let showDetails: Bool
    let onDelete: () -> Void
    @State private var copied = false

    var body: some View {
        let key = entry.key, trouble = entry.state != .works
        Button {
            guard let line = Keys.sshLine(key) else { return }
            UIPasteboard.general.string = line
            copied = true
            Task {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                copied = false
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                StatusMark(trouble ? .danger : .ok)
                VStack(alignment: .leading, spacing: 2) {
                    Text(key.label).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    if trouble || showDetails, let page = AppModel.shared.keyPage(key.raw) {
                        if trouble { Text(page.state.title).font(.caption).foregroundStyle(Theme.danger) }
                        if showDetails {
                            Text(page.fingerprint ?? "").font(.caption2.monospaced()).foregroundStyle(.secondary)
                            ForEach(page.protection) { f in
                                Text("\(f.label): \(f.value)").font(.caption2).foregroundStyle(f.isBad ? Theme.danger : .secondary)
                            }
                        }
                    }
                }
                Spacer()
                Image(systemName: copied ? "checkmark" : "doc.on.doc").foregroundStyle(copied ? Theme.online : Theme.accent)
            }
        }
        .contextMenu {
            if entry.state != .missing {
                Button(role: .destructive) { onDelete() } label: { Label("Delete key…", systemImage: "trash") }
            }
        }
    }
}

struct PairSheet: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let link: PairingLink
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                AppTile(size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pair a relay").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    Text(link.name).font(.headline)
                }
            }
            GroupedList {
                VStack(alignment: .leading, spacing: 2) {
                    Text("URL").font(.caption).foregroundStyle(.secondary)
                    Text(link.url.absoluteString).font(.footnote.monospaced()).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.rowPadding)
                Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 12)
                VStack(alignment: .leading, spacing: 2) {
                    Text("rk").font(.caption).foregroundStyle(.secondary)
                    Text(link.relay.rk).font(.footnote.monospaced())
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(Theme.rowPadding)
            }
            Text("The relay gets the public keys of this iPhone. It can then ask for signatures. Each one needs your Face ID. You choose banners in the next step.")
                .font(.footnote).foregroundStyle(.secondary)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(Theme.danger)
            }
            Spacer(minLength: 0)
            HStack {
                Button("Cancel") { dismiss() }.buttonStyle(.bordered)
                Button {
                    working = true
                    Task {
                        error = await model.pair(link)?.description
                        working = false
                        if error == nil { dismiss() }
                    }
                } label: {
                    if working { ProgressView() } else { Text("Pair").frame(maxWidth: .infinity) }
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .disabled(working)
            }
            .controlSize(.large)
        }
        .padding(20)
        .presentationBackground(Theme.background)
    }
}

/// Asks once after a pairing if the relay may send banners. Until a yes, it has no push address.
struct BannerSheet: View {
    @EnvironmentObject var model: AppModel
    let relay: Relay
    let offer: BannerOffer

    var body: some View {
        let words = PhoneText.bannerOffer(offer, relay: relay.name)
        VStack(alignment: .leading, spacing: 16) {
            Text(words.fact).font(.headline)
            Text(words.sentence ?? "").font(.subheadline).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if offer == .notPossible {
                Button("Done") { answer(false) }.buttonStyle(.borderedProminent)
            } else {
                Button("Turn on banners") { answer(true) }.buttonStyle(.borderedProminent)
                Button("Not now") { answer(false) }
            }
        }
        .controlSize(.large)
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .presentationBackground(Theme.background)
    }

    private func answer(_ on: Bool) {
        model.closeSheet()
        Task { await model.setBanners(on, rk: relay.rk) }
    }
}

/// The request card in a sheet that opens exactly as tall as the card, so Approve and Deny
/// always show. It can still be dragged to full height.
struct CardSheet: View {
    @ObservedObject var controller: ApprovalController
    @State private var height: CGFloat = 0
    @State private var detent: PresentationDetent = .medium

    var body: some View {
        ScrollView {
            ApprovalCard(model: controller) { h in
                // The card's own padding leaves room for the drag indicator, so no extra space.
                let fit = ceil(h)
                guard abs(fit - height) > 1 else { return }
                height = fit
                // A sheet that the owner dragged to full height stays there.
                if detent != .large { detent = .height(fit) }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents(height > 0 ? [.height(height), .large] : [.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
        .presentationBackground(Theme.background)
    }
}
