#if os(macOS)
import AgentSignCore
import SwiftUI

/// The keys of this Mac and of the YubiKey, and the dialogs that change them.
struct KeysPage: View {
    let desk: DeskSnapshot
    let actions: DeskActions
    @AppStorage(DeskSettings.showDetailsKey) private var showDetails = false
    @AppStorage(DeskSettings.allowYubiKeyDeleteKey) private var allowYubiKeyDelete = false
    /// Step 1 of a key change: the dialog that says what happens.
    @State private var confirming: KeyAction?
    /// Step 2: the typed key name and the PIN.
    @State private var sheet: KeyAction?
    @State private var showNewMacKey = false

    var body: some View {
        DeskSection("Keys") { keys }
            .alert(confirming?.title ?? "", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                   presenting: confirming) { a in
                Button("Continue", role: a.isDestructive ? ButtonRole.destructive : nil) {
                    // After the dialog has closed, or the sheet may not show.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { sheet = a }
                }
                Button("Cancel", role: .cancel) {
                    if case .deleteFromYubiKey = a { allowYubiKeyDelete = false }
                }
            } message: { a in
                Text(a.explanation)
            }
            .sheet(item: $sheet) { a in
                KeyActionSheet(action: a, actions: actions) {
                    sheet = nil
                    // The setting allows one try: a cancel counts too.
                    if case .deleteFromYubiKey = a { allowYubiKeyDelete = false }
                }
            }
            .background(
                Color.clear.sheet(isPresented: $showNewMacKey) {
                    NewMacKeySheet(existing: desk.keys.map(\.name), actions: actions) { showNewMacKey = false }
                }
            )
    }

    @ViewBuilder private var keys: some View {
        DeskRow {
            HStack(spacing: 8) {
                StatusDot(desk.yubiKey.plugged ? Theme.online : Theme.idle)
                Text("YubiKey").fontWeight(.medium)
                Spacer(minLength: 0)
                Text(desk.yubiKey.plugged ? "Plugged in" : "Not plugged in").font(.callout).foregroundStyle(.secondary)
            }
        }
        ForEach(desk.keys) { k in
            Hairline()
            DeskRow {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Image(systemName: k.isEnclave ? "touchid" : "key.fill")
                            .foregroundStyle(.secondary).frame(width: 16)
                        Text(k.name).fontWeight(.medium)
                        Spacer(minLength: 0)
                        Text(showDetails ? k.sourceLong : k.source).font(.callout).foregroundStyle(.secondary)
                        keyMenu(k)
                    }
                    if showDetails { MonoLine(text: k.fingerprint) }
                }
            }
        }
        // YubiKey slots that Agent Sign holds no key for.
        ForEach(desk.freeSlots) { s in
            Hairline()
            DeskRow {
                HStack(spacing: 8) {
                    Image(systemName: "key").foregroundStyle(.tertiary).frame(width: 16)
                    Text(s.name).foregroundStyle(.secondary)
                    Text("slot \(s.slot), \(s.inAgent ? "on the YubiKey" : "empty or not loaded")")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if s.inAgent {
                        Button("Add") { Task { @MainActor in await actions.addFromYubiKey(s.name) } }
                            .help("Use the key in slot \(s.slot) as \(s.name)")
                            .disabled(desk.keyBusy)
                    } else {
                        Button("Create on YubiKey\u{2026}") { confirming = .createOnYubiKey(s.name) }
                            .help("Make a key in slot \(s.slot), only if it is empty")
                            .disabled(desk.keyBusy || !desk.yubiKey.plugged)
                    }
                }
            }
        }
        Hairline()
        DeskRow {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if desk.keyBusy { ProgressView().controlSize(.small) }
                Text(desk.keyMessage ?? "")
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("New Mac key\u{2026}") { showNewMacKey = true }
                    .disabled(desk.keyBusy)
            }
        }
    }

    /// What the owner can do with a key: the rules decide (DeskKeyRules).
    @ViewBuilder private func keyMenu(_ k: DeskSnapshot.KeyInfo) -> some View {
        let choices = k.isEnclave
            ? DeskKeyRules.macActions()
            : DeskKeyRules.yubiKeyActions(inKeys: true, inAgent: desk.yubiKey.loaded.contains(k.name),
                                          allowDelete: allowYubiKeyDelete && k.slot != nil)
        Menu {
            ForEach(choices, id: \.self) { a in
                switch a {
                case .deleteMac:
                    Button("Delete\u{2026}", role: .destructive) { confirming = .deleteMac(k.name) }
                case .removeFromAgentSign:
                    Button("Remove from Agent Sign\u{2026}") { confirming = .removeYubiKey(k.name) }
                case .deleteFromYubiKey:
                    Button("Delete from YubiKey\u{2026}", role: .destructive) {
                        // Finds the YubiKey and checks its key first, so the dialog can name both.
                        Task { @MainActor in
                            if let a = await actions.prepareDeleteFromYubiKey(k.name) { confirming = a }
                        }
                    }
                case .addFromYubiKey, .createOnYubiKey:
                    EmptyView()
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(desk.keyBusy)
        .help("Key actions")
    }
}
#endif
