import Foundation

/// A host key that the owner may trust, and what this device knows about it.
public struct HostKeyToTrust: Equatable, Identifiable, Sendable {
    public let fingerprint: String
    public let relay: String
    /// The host in the ssh command. It stands under the field, and never in it.
    public let claimed: Claim?
    /// The names in the known_hosts files of this Mac. Always empty on the iPhone.
    public let knownAs: [String]
    /// The other keys that the owner trusts: fingerprint to name.
    public let pins: [String: String]
    public var id: String { fingerprint }

    public init(fingerprint: String, relay: String, claimed: Claim? = nil, knownAs: [String] = [], pins: [String: String]) {
        self.fingerprint = fingerprint
        self.relay = relay
        self.claimed = claimed
        self.knownAs = knownAs
        self.pins = pins.filter { $0.key != fingerprint }
    }

    /// The key of a login to an unknown host. Nil for any other request: a different key has no
    /// trust on the card.
    public init?(_ review: Review, pins: [String: String]) {
        guard case .login(let f)? = review.facts, f.host == .unknown, review.refusal == nil else { return nil }
        self.init(fingerprint: f.fingerprint, relay: review.relayName, claimed: review.claims.host, knownAs: f.knownAs, pins: pins)
    }

    /// What the field starts with: a name from this Mac's own files, and only one that needs no warning.
    public var firstName: String { knownAs.first { HostName.choice($0, pins: pins) == .ok } ?? "" }

    /// `pasted`: the fingerprint that the owner compares, if any.
    public func mayTrust(_ typed: String, pasted: String = "") -> Bool {
        HostName.choice(typed, pins: pins).mayTrust && CardText.Trust.compare(pasted, with: fingerprint)?.tone != .danger
    }
}

#if canImport(SwiftUI)
import SwiftUI

/// The content of the sheet "Trust this host key", on both devices. On the iPhone the sheet around it
/// has the title and Cancel, and scrolls. On the Mac everything is here. It never approves a request.
public struct TrustForm: View {
    @FocusState private var focus: Field?
    @State private var name: String
    @State private var pasted: String
    @State private var compares: Bool
    @State private var problem: String?
    private enum Field { case name, pasted }

    private let key: HostKeyToTrust
    private let requestEnded: Bool
    private let trust: (String) -> String?
    private let cancel: () -> Void

    /// `trust` gets the name, and returns why it was not saved, or nil. The caller then closes the sheet.
    /// `cancel` is for the button on the Mac. `typed` and `pasted`: only for a sample.
    public init(_ key: HostKeyToTrust, requestEnded: Bool = false, typed: String? = nil, pasted: String? = nil,
                trust: @escaping (String) -> String?, cancel: @escaping () -> Void = {}) {
        self.key = key
        self.requestEnded = requestEnded
        self.trust = trust
        self.cancel = cancel
        _name = State(initialValue: typed ?? key.firstName)
        _pasted = State(initialValue: pasted ?? "")
        _compares = State(initialValue: pasted != nil)
    }

    private typealias Texts = CardText.Trust
    private var choice: HostName.Choice { HostName.choice(name, pins: key.pins) }
    private var mayTrust: Bool { key.mayTrust(name, pasted: compares ? pasted : "") }

    public var body: some View {
        VStack(alignment: .leading, spacing: Theme.Size.blockGap) {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                #if os(macOS)
                Text(verbatim: Texts.title).textRole(.status).accessibilityAddTraits(.isHeader)
                #endif
                if requestEnded { NoteLine(Words(.gray, Texts.requestEnded)) }
                if key.knownAs.isEmpty {
                    NameText(Texts.compareFirst.fact).textRole(.value, color: Theme.Ink.secondary)
                    if let command = Texts.compareFirst.command { CommandRow(command) }
                } else {
                    NameText(Texts.effect).textRole(.value, color: Theme.Ink.secondary)
                }
            }
            FactGroup(rows)
            VStack(alignment: .leading, spacing: Theme.Size.groupHeaderGap) {
                field(Texts.field, $name, .name, mono: false)
                underName
            }
            comparison
            if let problem { NoteLine(Words(.danger, problem)) }
            buttons
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { focus = .name }
        .onChange(of: name) { problem = nil }
    }

    private var rows: [CheckedRow] {
        [.init(Texts.hostKey, key.fingerprint, mono: true)]
            + (key.knownAs.isEmpty ? [] : [CardModel.knownHostsRow(key.knownAs)])
    }

    @ViewBuilder private var underName: some View {
        if let note = Texts.note(choice, typed: name) {
            NoteLine(note)
        } else if choice == .ok {
            // With a name from known_hosts, the sentence stands under the title.
            if key.knownAs.isEmpty { NameText(Texts.effect).textRole(.note) }
        } else if let host = key.claimed {
            ClaimGroup([.init("Host", host)], relay: key.relay).padding(.top, Theme.Space.s)
        }
    }

    @ViewBuilder private var comparison: some View {
        if compares {
            VStack(alignment: .leading, spacing: Theme.Size.groupHeaderGap) {
                field(Texts.compareField, $pasted, .pasted, mono: true)
                if let same = Texts.compare(pasted, with: key.fingerprint) { NoteLine(same) }
            }
        } else {
            CardLink(text: Texts.compareLink, identifier: "trust.compare") {
                compares = true
                focus = .pasted
            }
        }
    }

    private func field(_ label: String, _ text: Binding<String>, _ me: Field, mono: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        return VStack(alignment: .leading, spacing: Theme.Size.groupHeaderGap) {
            NameText(label).textRole(.note).accessibilityHidden(true)
            TextField("", text: text)
                .textFieldStyle(.plain)
                .textRole(.row, mono: mono)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.asciiCapable)
                #endif
                .focused($focus, equals: me)
                .onSubmit(submit)
                .accessibilityLabel(Text(verbatim: label))
                .accessibilityIdentifier(me == .name ? "trust.name" : "trust.fingerprint")
                .padding(.horizontal, Theme.Space.s)
                .frame(minHeight: Theme.Size.timeButton)
                .background(Theme.cardSurface, in: shape)
                .overlay(shape.strokeBorder(focus == me ? Theme.Ink.link : Theme.controlBorder, lineWidth: focus == me ? 2 : 1))
        }
    }

    private var button: CardModel.Button {
        var near = false
        if case .near = choice { near = true }
        return .init(.approve, Texts.button(choice, typed: name), near ? .neutral : .primary, isReady: mayTrust)
    }

    @ViewBuilder private var buttons: some View {
        #if os(macOS)
        // The whole name stands in the field. Here a long one is cut in its middle.
        HStack(spacing: Theme.Space.s) {
            Spacer(minLength: 0)
            Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
            let save = Button(action: submit) { Text(verbatim: button.text).lineLimit(1).truncationMode(.middle) }
                .accessibilityIdentifier("trust.save").accessibilityLabel(Text(verbatim: button.text))
            if button.look == .primary { save.mainButton().disabled(!mayTrust) } else { save.disabled(!mayTrust) }
        }
        #else
        CardButton(button, identifier: "trust.save", action: submit)
        #endif
    }

    /// Return in a field does the same as the button, and nothing while the button is off.
    private func submit() {
        guard mayTrust else { return }
        problem = trust(name.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

#if os(macOS)
/// The form in a window of its own.
struct DeskTrustView: View {
    let key: HostKeyToTrust
    var requestEnded = false
    var typed: String?
    var pasted: String?
    let trust: (String) -> String?
    let cancel: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        TrustForm(key, requestEnded: requestEnded, typed: typed, pasted: pasted, trust: trust, cancel: cancel)
            .padding(Theme.Size.cardPadding)
            .frame(width: Theme.Size.trustSheetWidth)
            .background(Theme.cardPage)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Theme.cardEdge, lineWidth: 1))
    }
}
#endif

/// One line under a field: a mark, and the words in its color.
private struct NoteLine: View {
    let words: Words
    init(_ words: Words) { self.words = words }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            if let symbol = CardText.symbol(words.tone) { Image(systemName: symbol).accessibilityHidden(true) }
            NameText(words.fact)
        }
        .textRole(.value, color: ink)
    }

    private var ink: Color {
        switch words.tone {
        case .ok: return Theme.Ink.ok
        case .notice: return Theme.Ink.warning
        case .danger: return Theme.Ink.danger
        case .plain, .gray, .busy: return Theme.Ink.secondary
        }
    }
}
#endif
