import Combine
import AgentSignCore
import SwiftUI
import UIKit

struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var showPaste = false
    @State private var pasted = ""
    @State private var confirmReplace = false
    @State private var showNewKey = false
    /// Step 1 of a delete: the confirmation dialog for this key.
    @State private var confirmDelete: PhoneKey?
    /// Step 2 of a delete: the sheet where the owner types the key's name.
    @State private var typedDelete: PhoneKey?
    /// Shared with the notification card through the App Group. Off by default.
    @AppStorage(Theme.showDetailsKey, store: UserDefaults.appGroup) private var showDetails = false
    private let timer = Timer.publish(every: 4, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            List {
                Section { statusHeader }
                waitingSection
                relaysSection
                keysSection
                hostsSection
                historySection
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("Agent Sign")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { DetailsToggle(on: $showDetails) }
            }
            .refreshable { await model.refresh() }
            .task {
                await model.checkNotifications()
                await model.syncTokens()
                await model.refresh()
            }
            .onReceive(timer) { _ in
                if scenePhase == .active { Banners.sweepExpired(); Task { await model.refresh() } }
            }
            .sheet(item: $model.opened) { o in
                CardSheet(controller: o.controller)
            }
            .sheet(item: Binding(get: { model.pairing.map { PairBox(link: $0) } },
                                 set: { model.pairing = $0?.link })) { box in
                PairSheet(link: box.link)
                    .presentationDetents([.medium])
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
            .confirmationDialog("Replace all signing keys?", isPresented: $confirmReplace, titleVisibility: .visible) {
                Button("Replace keys", role: .destructive) { Task { await model.createKeys() } }
            } message: {
                Text("Each signing key gets a new key with the same name. The old private keys are destroyed. Hosts, GitHub, and servers that trust them stop accepting them. The paired relays get the new public keys.")
            }
            .confirmationDialog(confirmDelete.map { "Delete the key \($0.raw)?" } ?? "Delete the key?",
                                isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                                titleVisibility: .visible, presenting: confirmDelete) { k in
                // Open the typed-name sheet after the dialog has gone, or iOS may drop it.
                Button("Continue", role: .destructive) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { typedDelete = k }
                }
                Button("Cancel", role: .cancel) {}
            } message: { k in
                Text(deleteText(k))
            }
            .sheet(isPresented: $showNewKey, onDismiss: { model.showPendingNotice() }) {
                NewKeySheet()
            }
            .sheet(item: $typedDelete, onDismiss: { model.showPendingNotice() }) { k in
                DeleteKeySheet(key: k)
                    .presentationDetents([.medium, .large])
            }
            .alert("Agent Sign", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(model.notice ?? "")
            }
        }
        .tint(Theme.accent)
    }

    // MARK: Status

    /// The big status line, as in Tailscale: a dot and one word for the state of the phone.
    private var status: (text: String, color: Color) {
        if !model.someKeys { return ("No keys", Theme.idle) }
        if !model.keysReady { return ("A key is missing", Theme.warning) }
        if model.relays.isEmpty { return ("No relays", Theme.idle) }
        if !model.relayErrors.isEmpty { return ("Relay unreachable", Theme.warning) }
        return ("Ready", Theme.online)
    }

    private var statusHeader: some View {
        HStack(spacing: 14) {
            AppTile(size: 44)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    StatusDot(status.color, size: 10)
                    Text(status.text).font(.title3.weight(.semibold))
                }
                Text("This iPhone · \(model.relays.count) relay\(model.relays.count == 1 ? "" : "s")")
                    .font(.footnote).foregroundStyle(.secondary)
                if model.notificationsAllowed == false {
                    Button("Allow notifications") { Task { await model.allowNotifications() } }
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.borderless)
                } else {
                    Label(model.notificationsAllowed == true ? "Notifications on" : "Checking notifications",
                          systemImage: "bell")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .task { if model.notificationsAllowed == nil { await model.checkNotifications() } }
    }

    // MARK: Waiting

    private var waitingSection: some View {
        Section {
            if model.pending.isEmpty {
                Text("Nothing waiting").foregroundStyle(.secondary)
            }
            ForEach(model.pending) { p in
                Button { model.open(p) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: p.review.icon)
                            .foregroundStyle(.secondary).frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.review.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            Text("\(p.review.verb) · \(p.relay.name)").font(.caption).foregroundStyle(.secondary)
                            if showDetails {
                                Text("Expires \(Self.time(p.request.expires)) · \(p.request.id)")
                                    .font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        if case .refused = p.review.status {
                            Text("Refused").font(.caption.weight(.semibold)).foregroundStyle(Theme.danger)
                        }
                        switch p.review.status {
                        case .approvable: StatusDot(Theme.warning)
                        case .refused: StatusDot(Theme.danger)
                        case .finished: StatusDot(Theme.idle)
                        }
                    }
                }
            }
        } header: {
            Text("Waiting requests\(model.pending.isEmpty ? "" : " (\(model.pending.count))")")
        } footer: {
            if showDetails { Text("If a push is lost, the request still waits here until it expires.") }
        }
    }

    static func time(_ unix: Int) -> String {
        Date(timeIntervalSince1970: TimeInterval(unix)).formatted(date: .omitted, time: .shortened)
    }

    // MARK: Relays

    private var relaysSection: some View {
        Section {
            ForEach(model.relays) { r in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    StatusDot(model.relayErrors[r.rk] == nil ? Theme.online : Theme.danger)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(r.name).font(.subheadline.weight(.semibold))
                        if showDetails {
                            Text(r.url.absoluteString).font(.caption.monospaced()).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                            Text("rk \(r.rk)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                            Text("Paired \(r.paired.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption2).foregroundStyle(.secondary)
                        } else {
                            Text(r.url.host ?? r.url.absoluteString).font(.caption).foregroundStyle(.secondary)
                        }
                        if let e = model.relayErrors[r.rk] {
                            Text(e).font(.caption).foregroundStyle(Theme.danger).lineLimit(showDetails ? 6 : 2)
                        }
                        if r.keysStale == true {
                            HStack(spacing: 8) {
                                Label("Keys not synced", systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                                    .font(.caption).foregroundStyle(Theme.warning)
                                Button("Retry") { Task { await model.syncKeys(onlyStale: true) } }
                                    .font(.caption.weight(.semibold))
                                    .buttonStyle(.borderless)
                            }
                        }
                    }
                }
                .contextMenu {
                    Button { UIPasteboard.general.string = r.url.absoluteString } label: {
                        Label("Copy URL", systemImage: "doc.on.doc")
                    }
                    Button { UIPasteboard.general.string = r.rk } label: {
                        Label("Copy rk", systemImage: "doc.on.doc")
                    }
                    Button { Task { if let s = await model.syncKeys() { model.notice = s } } } label: {
                        Label("Send keys again", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                .swipeActions {
                    Button("Forget", role: .destructive) { model.forget(r) }
                }
            }
            Button {
                pasted = UIPasteboard.general.string?.hasPrefix("agentsign://") == true ? UIPasteboard.general.string! : ""
                showPaste = true
            } label: {
                Label("Pair a relay", systemImage: "plus")
            }
        } header: {
            Text("Relays\(model.relays.isEmpty ? "" : " (\(model.relays.count))")")
        }
    }

    // MARK: Keys

    private var keysSection: some View {
        Section {
            ForEach(model.keys) { k in
                KeyRow(key: k, showDetails: showDetails) { requestDelete(k) }
                    .swipeActions {
                        // Not role .destructive: the row stays until the owner types the name.
                        Button { requestDelete(k) } label: { Label("Delete", systemImage: "trash") }
                            .tint(Theme.danger)
                    }
            }
            // A key that is missing or not safe always shows, with details on or off.
            if model.keys.isEmpty {
                HStack {
                    StatusDot(Theme.danger)
                    Text("No signing key").font(.subheadline)
                    Spacer()
                    Text("Missing").font(.caption).foregroundStyle(Theme.danger)
                }
            }
            if !model.transportReady {
                HStack {
                    StatusDot(Theme.danger)
                    Text(PhoneKey.transport.label).font(.subheadline)
                    Spacer()
                    Text("Missing").font(.caption).foregroundStyle(Theme.danger)
                }
            }
            if !showDetails {
                ForEach(model.keys + [.transport]) { k in
                    ForEach(Array(Keys.details(k).filter { Self.isUnsafe($0.1) }.enumerated()), id: \.offset) { _, kv in
                        Label("\(k.label): \(kv.0) \(kv.1)", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(Theme.danger)
                    }
                }
            }
            if showDetails {
                DisclosureGroup("Key security details") {
                    ForEach(model.keys + [.transport]) { k in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(k.label).font(.subheadline.weight(.semibold))
                            ForEach(Array(Keys.details(k).enumerated()), id: \.offset) { _, kv in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(kv.0).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
                                    Text(kv.1).foregroundStyle(Self.isUnsafe(kv.1) ? Theme.danger : .primary)
                                }
                                .font(.caption)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            if model.needsFirstKeys {
                Button(model.someKeys ? "Create the missing keys" : "Create the keys") { Task { await model.createMissingKeys() } }
            }
            if model.transportReady {
                Button { showNewKey = true } label: { Label("New key…", systemImage: "plus") }
            }
            if !model.keys.isEmpty {
                Button("Replace all keys", role: .destructive) { confirmReplace = true }
            }
        } header: {
            Text("Keys\(model.keys.isEmpty ? "" : " (\(model.keys.count))")")
        } footer: {
            Text("Tap a key to copy its public key line. Private keys never leave the Secure Enclave.")
        }
    }

    /// Step 1 of a delete, or the reason the key cannot go.
    private func requestDelete(_ k: PhoneKey) {
        if let why = model.deleteRefusal(k) {
            model.notice = why
        } else {
            confirmDelete = k
        }
    }

    private func deleteText(_ k: PhoneKey) -> String {
        let relays = model.relays.map(\.name)
        let sync = relays.isEmpty ? "No relay is paired." : "These relays get the new key list: \(relays.joined(separator: ", "))."
        return "This destroys the private key of \(k.label) in the Secure Enclave. It cannot be undone, and no one can make the same key again. Servers and services that trust this key stop accepting it. \(sync) Next you type the key's name."
    }

    /// A key detail value that says the key is not safe.
    static func isUnsafe(_ v: String) -> Bool { v.contains("NOT") || v.contains("POSSIBLE") || v.contains("SYNC") }

    // MARK: Hosts

    private var hostsSection: some View {
        Section {
            if model.hostPins.isEmpty {
                Text("None yet. Trust a host from its first login request.").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(model.hostPins.sorted { $0.value < $1.value }, id: \.key) { fp, name in
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.subheadline.weight(.semibold))
                    if showDetails {
                        Text(fp).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.6)
                    }
                }
                .contextMenu {
                    Button { UIPasteboard.general.string = fp } label: {
                        Label("Copy fingerprint", systemImage: "doc.on.doc")
                    }
                }
                .swipeActions { Button("Remove", role: .destructive) { model.unpin(fp) } }
            }
        } header: {
            Text("Trusted hosts\(model.hostPins.isEmpty ? "" : " (\(model.hostPins.count))")")
        }
    }

    // MARK: History

    private var historySection: some View {
        Section {
            DisclosureGroup("History (\(model.history.count))") {
                ForEach(Array(model.history.enumerated()), id: \.offset) { _, line in
                    if showDetails {
                        Text(line).font(.caption.monospaced()).textSelection(.enabled)
                    } else {
                        Text(Self.withoutTime(line)).font(.caption).lineLimit(1)
                    }
                }
            }
        }
    }

    /// A history line without its "d MMM HH:mm:ss" stamp (the first three words).
    static func withoutTime(_ line: String) -> String {
        let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: false)
        return parts.count == 4 ? String(parts[3]) : line
    }
}

struct KeyRow: View {
    let key: PhoneKey
    let showDetails: Bool
    /// Starts a delete. Nil for a key that cannot be deleted.
    var onDelete: (() -> Void)?
    @State private var copied = false

    var body: some View {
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
                StatusDot(Keys.exists(key) ? Theme.online : Theme.danger)
                VStack(alignment: .leading, spacing: 2) {
                    Text(key.label).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Text(key.raw).font(.caption.monospaced()).foregroundStyle(.secondary)
                    if showDetails {
                        Text(Keys.fingerprint(key) ?? "missing").font(.caption2.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).minimumScaleFactor(0.6)
                        Text(key.tagString()).font(.caption2.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    } else if !Keys.exists(key) {
                        Text("Missing").font(.caption).foregroundStyle(Theme.danger)
                    }
                }
                Spacer()
                Image(systemName: copied ? "checkmark" : "doc.on.doc").foregroundStyle(copied ? Theme.online : Theme.accent)
            }
        }
        .contextMenu {
            if let fp = Keys.fingerprint(key) {
                Button { UIPasteboard.general.string = fp } label: {
                    Label("Copy fingerprint", systemImage: "doc.on.doc")
                }
            }
            if let line = Keys.sshLine(key) {
                Button { UIPasteboard.general.string = line } label: {
                    Label("Copy public key", systemImage: "key")
                }
            }
            if let onDelete {
                Button(role: .destructive) { onDelete() } label: {
                    Label("Delete key…", systemImage: "trash")
                }
            }
        }
    }
}

struct PairBox: Identifiable {
    var link: PairingLink
    var id: String { link.code }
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
            Text("The relay gets this phone's public keys and push token. It can then ask for signatures. Each one still needs your Face ID.")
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
                        error = await model.pair(link)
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
