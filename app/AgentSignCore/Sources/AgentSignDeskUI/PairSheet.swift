#if os(macOS)
import AgentSignCore
import SwiftUI

/// Pairs a relay with a pasted link. The form for the last look, and its errors, are the ones of the iPhone.
struct PairSheet: View {
    @EnvironmentObject private var navigation: DeskNavigation
    @State private var text: String
    @State private var isPairing: Bool
    @State private var paired: DeskKeyManager.Paired?
    /// The first relay needs the public keys on the servers.
    @State private var isFirst: Bool
    private let desk: DeskSnapshot
    private let actions: DeskActions
    private let error: PairError?
    /// The errors need the room, and name the command again when it helps.
    @State private var hasError: Bool
    /// The steps for a server that has no relay yet stand in place of the form.
    @State private var installsRelay = false
    private let close: () -> Void

    /// `text`, `isPairing`, `error`, `paired`: how it starts, for a sample.
    init(desk: DeskSnapshot, actions: DeskActions, text: String = "", isPairing: Bool = false, error: PairError? = nil, paired: DeskKeyManager.Paired? = nil,
         close: @escaping () -> Void) {
        self.desk = desk
        self.actions = actions
        self.error = error
        self.close = close
        _text = State(initialValue: text)
        _hasError = State(initialValue: error != nil)
        _isPairing = State(initialValue: isPairing)
        _paired = State(initialValue: paired)
        _isFirst = State(initialValue: desk.relays.isEmpty)
    }

    var body: some View {
        if let paired {
            DeskSheet("Pair a relay") { PairedEnd(paired: paired, isFirst: isFirst, close: close) }
        } else if desk.keys.isEmpty {
            DeskSheet("Pair a relay", "This Mac needs at least one key first.") {
                SheetButtons("Show keys", run: {
                    close()
                    navigation.go(.keys)
                }, cancel: close)
            }
        } else if installsRelay {
            ServerHelpSheet(topic: .relay, button: "Back") { installsRelay = false }
        } else {
            DeskSheet("Pair a relay") {
                if !hasError {
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        HStack {
                            Text("On your server, run:").textRole(.value, color: Theme.Ink.secondary)
                            Spacer()
                            Button("Install the relay first…") { installsRelay = true }
                        }
                        CommandRow("sudo agent-sign pair")
                    }
                }
                FormField("Pairing link", text: $text, mono: true).disabled(isPairing)
                    .onChange(of: text) { hasError = false }
                form
            }
        }
    }

    @ViewBuilder private var form: some View {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch Result(catching: { try PairingLink(typed) }) {
        case .success(let link):
            PairForm(relay: link.name, address: PairProblem.address(link.url), device: desk.device, words: .mac, error: error, isRunning: isPairing, pair: { device in
                isPairing = true
                defer { isPairing = false }
                switch await actions.pair(link, device) {
                case .success(let p): paired = p
                case .failure(let e):
                    hasError = true
                    return e
                }
                return nil
            }, showRelay: { rk in
                close()
                navigation.go(.relay(rk))
            }, close: close)
            // Another link starts again, with no old error.
            .id(typed)
        case .failure(let e):
            if !typed.isEmpty {
                let words = PhoneText.badLink(e)
                FieldNote(words.oneText, isError: words.tone == .danger)
            }
            SheetButtons("Pair", isReady: false, run: {}, cancel: close)
        }
    }
}

/// The end of a pairing. After the first one the servers still need the public keys.
private struct PairedEnd: View {
    let paired: DeskKeyManager.Paired
    let isFirst: Bool
    let close: () -> Void

    var body: some View {
        let name = paired.relay.name
        SheetEnd(Words(.ok, "\(name) is paired", isFirst ? "One thing is left: your servers must accept the new keys." : nil), close: close) {
            if paired.notice != nil {
                FieldNote(CardText.trouble(.relayIsNewer, relay: name, .mac).fact)
            }
            if isFirst {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(paired.keys.enumerated()), id: \.element.name) { i, k in
                        if i > 0 { Hairline().padding(.horizontal, Theme.rowPadding.leading) }
                        HStack(spacing: Theme.Space.m) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: k.name).textRole(.row)
                                NameText(Self.place(k.name)).textRole(.note)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityElement(children: .combine)
                            CopyKeyButton(publicKey: k.line)
                        }
                        .padding(Theme.rowPadding)
                    }
                }
                .background(Theme.cardSurface, in: RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
            }
        }
    }

    /// Where the public key goes.
    static func place(_ name: String) -> String {
        switch KeyNames.macKind(name) ?? KeyNames.yubiKeySlot(named: name)?.kind {
        case .git?: return "On GitHub, as a signing key"
        case .sshCA?: return "As cert-authority on each server"
        case .login?, nil: return "In ~/.ssh/authorized_keys on each server"
        }
    }
}
#endif
