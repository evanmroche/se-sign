import Combine
import SESignCore
import SwiftUI
import UIKit

struct HomeView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var showPaste = false
    @State private var pasted = ""
    @State private var confirmReplace = false
    private let timer = Timer.publish(every: 4, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            List {
                Section { statusCard }
                waitingSection
                relaysSection
                keysSection
                hostsSection
                historySection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("SE Sign")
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
                TextField("sesign://pair?...", text: $pasted).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Continue") {
                    if let u = URL(string: pasted.trimmingCharacters(in: .whitespacesAndNewlines)) { model.openLink(u) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Run `sudo se-sign pair` on the relay host. Scan its QR code with the Camera, or paste the link here.")
            }
            .confirmationDialog("Replace all three keys?", isPresented: $confirmReplace, titleVisibility: .visible) {
                Button("Replace keys", role: .destructive) { model.createKeys() }
            } message: {
                Text("The old keys are deleted. Hosts and GitHub stop accepting them, and every relay must be paired again.")
            }
            .alert("SE Sign", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(model.notice ?? "")
            }
        }
    }

    // MARK: Status

    private var statusCard: some View {
        HStack(spacing: 14) {
            AppTile(size: 52)
            VStack(alignment: .leading, spacing: 4) {
                Text(model.keysReady ? "Keys ready" : (model.someKeys ? "A key is missing" : "No keys yet")).font(.headline)
                Text("\(model.relays.count) relay\(model.relays.count == 1 ? "" : "s") paired")
                    .font(.footnote).foregroundStyle(.secondary)
                if model.notificationsAllowed == false {
                    Button("Allow notifications") { Task { await model.allowNotifications() } }
                        .font(.footnote.weight(.semibold))
                } else {
                    Label(model.notificationsAllowed == true ? "Notifications on" : "Checking notifications",
                          systemImage: "bell.fill")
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
                Label("Nothing waiting", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
            ForEach(model.pending) { p in
                Button { model.open(p) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: p.review.icon)
                            .foregroundStyle(.orange).frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.review.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            Text("\(p.review.verb), \(p.relay.name)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if case .refused = p.review.status {
                            Text("Refused").font(.caption.weight(.semibold)).foregroundStyle(.red)
                        }
                    }
                }
            }
        } header: {
            Text("Waiting")
        } footer: {
            Text("If a push is lost, the request still waits here until it expires.")
        }
    }

    // MARK: Relays

    private var relaysSection: some View {
        Section("Relays") {
            ForEach(model.relays) { r in
                VStack(alignment: .leading, spacing: 3) {
                    Text(r.name).font(.subheadline.weight(.semibold))
                    Text(r.url.host ?? r.url.absoluteString).font(.caption).foregroundStyle(.secondary)
                    Text("rk \(r.rk)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                    if let e = model.relayErrors[r.rk] {
                        Text(e).font(.caption).foregroundStyle(.red).lineLimit(3)
                    }
                }
                .swipeActions {
                    Button("Forget", role: .destructive) { model.forget(r) }
                }
            }
            Button {
                pasted = UIPasteboard.general.string?.hasPrefix("sesign://") == true ? UIPasteboard.general.string! : ""
                showPaste = true
            } label: {
                Label("Pair a relay", systemImage: "plus.circle.fill")
            }
        }
    }

    // MARK: Keys

    private var keysSection: some View {
        Section {
            ForEach(PhoneKey.signing, id: \.self) { k in
                KeyRow(key: k)
            }
            DisclosureGroup("Key security details") {
                ForEach(PhoneKey.allCases, id: \.self) { k in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(k.label).font(.subheadline.weight(.semibold))
                        ForEach(Array(Keys.details(k).enumerated()), id: \.offset) { _, kv in
                            HStack(alignment: .firstTextBaseline) {
                                Text(kv.0).foregroundStyle(.secondary).frame(width: 110, alignment: .leading)
                                Text(kv.1).foregroundStyle(kv.1.contains("NOT") || kv.1.contains("POSSIBLE") || kv.1.contains("SYNC") ? .red : .primary)
                            }
                            .font(.caption)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            if !model.keysReady {
                Button(model.someKeys ? "Create the missing keys" : "Create the keys") { model.createMissingKeys() }
            }
            if model.someKeys {
                Button("Replace all keys", role: .destructive) { confirmReplace = true }
            }
        } header: {
            Text("Keys")
        } footer: {
            Text("Tap a key to copy its public key line. Private keys never leave the Secure Enclave.")
        }
    }

    // MARK: Hosts

    private var hostsSection: some View {
        Section {
            if model.hostPins.isEmpty {
                Text("None yet. Trust a host from its first login request.").font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(model.hostPins.sorted { $0.value < $1.value }, id: \.key) { fp, name in
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.subheadline.weight(.semibold))
                    Text(fp).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.6)
                }
                .swipeActions { Button("Remove", role: .destructive) { model.unpin(fp) } }
            }
        } header: {
            Text("Trusted hosts")
        }
    }

    // MARK: History

    private var historySection: some View {
        Section {
            DisclosureGroup("History (\(model.history.count))") {
                ForEach(Array(model.history.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        }
    }
}

struct KeyRow: View {
    let key: PhoneKey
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
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(key.label).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Text(Keys.fingerprint(key) ?? "missing").font(.caption2.monospaced()).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.6)
                }
                Spacer()
                Image(systemName: copied ? "checkmark" : "doc.on.doc").foregroundStyle(copied ? .green : .accentColor)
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
                AppTile(size: 44)
                VStack(alignment: .leading) {
                    Text("PAIR A RELAY").font(.caption2.weight(.semibold)).tracking(0.6).foregroundStyle(.secondary)
                    Text(link.name).font(.headline)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Label(link.url.absoluteString, systemImage: "link")
                Label("rk \(link.relay.rk)", systemImage: "key.horizontal").font(.footnote.monospaced())
            }
            .font(.subheadline)
            Text("The relay gets this phone's public keys and push token. It can then ask for signatures. Each one still needs your Face ID.")
                .font(.footnote).foregroundStyle(.secondary)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.red)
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
                .disabled(working)
            }
            .controlSize(.large)
        }
        .padding(20)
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
                detent = .height(fit)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationDetents(height > 0 ? [.height(height), .large] : [.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
    }
}
