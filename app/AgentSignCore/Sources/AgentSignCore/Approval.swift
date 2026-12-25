#if canImport(UIKit)
import SwiftUI
import UIKit

/// The names that the app and the notification card use for the controller.
public typealias ApprovalController = RequestController

extension RequestController {
    public convenience init(relay: Relay, requestID: String, cached: SignedResponse? = nil) {
        // The service extension passes the relay's answer on. Its signature is checked again here.
        let checked = cached.flatMap { $0.verify(with: relay) ? try? $0.request() : nil }
        self.init(relay: relay, requestID: requestID, cached: checked, services: .live(relay), words: .current)
    }

    public convenience init(relay: Relay, request: SignRequest) {
        self.init(relay: relay, requestID: request.id, cached: request, services: .live(relay), words: .current)
    }

    /// Loads the request, and keeps it up to date.
    public func refresh() async { start() }

    /// Pins the unknown host key under a name the owner chose, then runs the checks again.
    public func trust(as name: String) {
        guard let fp = review?.unknownHostKey, !name.isEmpty else { return }
        var pins = Store.hostPins
        pins[fp] = name
        Store.hostPins = pins
        recheck()
    }
}

extension UserDefaults {
    /// The App Group's defaults, shared by the app and its extensions. Standard if the group is unset.
    public static var appGroup: UserDefaults { UserDefaults(suiteName: Store.appGroup) ?? .standard }
}

/// The card: what is asked, what the app checked, and Approve or Deny.
public struct ApprovalCard: View {
    @ObservedObject var model: ApprovalController
    var onHeight: ((CGFloat) -> Void)?
    /// Shared with the app through the App Group. Off by default.
    @AppStorage(Theme.showDetailsKey, store: UserDefaults.appGroup) private var showDetails = false
    @State private var naming = false
    @State private var hostName = ""
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scene

    public init(model: ApprovalController, onHeight: ((CGFloat) -> Void)? = nil) {
        self.model = model
        self.onHeight = onHeight
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let v = model.review {
                header(v)
                notices
                rows(v)
                if let others = model.request?.others, !others.isEmpty {
                    // Another device was asked too: an answer there ends this request.
                    Label("Also asked: \(others.joined(separator: ", ")). The first answer wins.", systemImage: "rectangle.stack")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !v.body.isEmpty { messageBody(v.visibleBody(showDetails: showDetails)) }
                if v.hasDetails { DetailsToggle(on: $showDetails) }
                if v.unknownHostKey != nil, v.status == .approvable, isAsked { trustButton }
                if !v.durations.isEmpty, v.status == .approvable, isAsked { durationPicker }
            }
            footer
        }
        .padding(16)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { g in Color.clear.preference(key: CardHeightKey.self, value: g.size.height) })
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onPreferenceChange(CardHeightKey.self) { h in onHeight?(h) }
        .animation(.snappy(duration: 0.25), value: model.phase)
        .animation(.snappy(duration: 0.2), value: showDetails)
        .onAppear {
            // This card shows the whole subject and every notice at all times.
            model.openSubject()
            model.voiceOver = voiceOver
            model.appeared()
        }
        .onDisappear { model.disappeared() }
        .onChange(of: voiceOver) { model.voiceOver = voiceOver }
        .onChange(of: scene) { if scene == .active { model.cameBack() } }
        .alert("Name this host", isPresented: $naming) {
            TextField("server", text: $hostName).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Trust") { model.trust(as: hostName.trimmingCharacters(in: .whitespaces)) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only do this if you expected a login to a new host. The fingerprint is \(model.review?.unknownHostKey ?? "").")
        }
    }

    private func header(_ v: Review) -> some View {
        HStack(spacing: 12) {
            AppTile(size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(v.kindLabel).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Text(v.title).font(.headline)
            }
            Spacer(minLength: 0)
            // The relay's name: it has no row of its own.
            HStack(spacing: 6) {
                StatusDot(statusColor(v))
                Text(v.relayName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    /// Green only after the relay confirmed the approval, red when refused.
    private func statusColor(_ v: Review) -> Color {
        if v.refusal != nil { return Theme.danger }
        return model.phase == .approved ? Theme.online : Theme.idle
    }

    private func rows(_ v: Review) -> some View {
        GroupedList {
            ForEach(Array(v.visibleRows(showDetails: showDetails).enumerated()), id: \.offset) { i, row in
                if i > 0 { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 44) }
                RowView(row: row)
            }
        }
    }

    private func messageBody(_ lines: [String]) -> some View {
        Text(lines.joined(separator: "\n"))
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
    }

    /// In a notification, a text field brings up the keyboard, which pushes the card off the
    /// top. So the card trusts with one tap under the suggested name, and typing a name is
    /// only offered in the app.
    @ViewBuilder private var trustButton: some View {
        let suggestion = model.review?.suggestedHostName
        HStack(spacing: 16) {
            if let suggestion {
                Button { model.trust(as: suggestion) } label: {
                    Label("Trust as \u{201C}\(suggestion)\u{201D}", systemImage: "checkmark.shield")
                }
            }
            if !Self.inExtension {
                Button {
                    hostName = suggestion ?? ""
                    naming = true
                } label: {
                    if suggestion == nil { Label("Trust this host", systemImage: "checkmark.shield") } else { Text("Other name") }
                }
            } else if suggestion == nil {
                Text("Open Agent Sign to name this host.").foregroundStyle(.secondary)
            }
        }
        .font(.subheadline.weight(.semibold))
        .tint(Theme.accent)
    }

    static var inExtension: Bool { Bundle.main.bundlePath.hasSuffix(".appex") }

    /// The owner is asked now, so the times and the switches work.
    private var isAsked: Bool { model.phase == .notReady || model.phase == .ready }

    private var notices: some View {
        let items = model.card.notices + model.card.grants.filter(\.isShown).compactMap(\.notice)
        return ForEach(Array(items.enumerated()), id: \.offset) { _, n in
            VStack(alignment: .leading, spacing: 4) {
                Text(n.fact).font(.subheadline.weight(.semibold)).foregroundStyle(n.level >= .high ? Theme.danger : Theme.warning)
                if let more = n.sentence { Text(more).font(.footnote) }
                if let t = n.toggle {
                    Toggle(t.text, isOn: Binding { t.isOn } set: { model.set(t.danger, $0) })
                        .font(.subheadline)
                        .disabled(!t.isEnabled)
                }
            }
        }
    }

    @ViewBuilder private var footer: some View {
        let f = model.card.footer
        if let r = f.result { result(r) }
        if let time = f.time {
            HStack {
                Text(time).monospacedDigit()
                Spacer(minLength: 8)
                if let right = f.right { Text(right) }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        // This card cannot open the app.
        let buttons = f.buttons.filter { $0.action != .openApp }
        if !buttons.isEmpty {
            HStack(spacing: 10) { ForEach(buttons, id: \.identifier) { button($0) } }
                .controlSize(.large)
                .fontWeight(.semibold)
        }
    }

    /// One button per time, like a segmented control. Buttons work in a notification view,
    /// where menus may not open.
    private var durationPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel("Allow for")
            HStack(spacing: 6) {
                ForEach(model.card.times, id: \.seconds) { t in
                    let on = t.isPicked
                    Button { model.pick(t.seconds) } label: {
                        Text(t.text).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .foregroundStyle(on ? Color.white : Color.primary)
                            .background(on ? Theme.accent : Color(.tertiarySystemFill),
                                        in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(t.spoken)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
    }

    @ViewBuilder private func button(_ b: CardModel.Button) -> some View {
        let main = b.look == .primary
        let label = Text(b.text).frame(maxWidth: .infinity)
        Group {
            if main {
                Button { model.perform(b.action) } label: { label }.buttonStyle(.borderedProminent).tint(Theme.accent)
            } else {
                Button { model.perform(b.action) } label: { label }.buttonStyle(.bordered).tint(Color.primary)
            }
        }
        .disabled(!b.isReady)
        .accessibilityLabel(b.spoken)
        .accessibilityIdentifier(b.identifier)
    }

    private func result(_ r: CardModel.Result) -> some View {
        HStack(spacing: 10) {
            if r.words.tone == .busy { ProgressView() } else { Image(systemName: r.symbol ?? "checkmark.seal.fill").font(.title3) }
            VStack(alignment: .leading, spacing: 2) {
                Text(r.words.fact).font(.subheadline.weight(.semibold))
                if let more = r.words.sentence { Text(more).font(.footnote) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(color(r.words.tone))
        .frame(minHeight: 50)
    }

    private func color(_ t: Tone) -> Color {
        switch t {
        case .ok: return Theme.online
        case .danger: return Theme.danger
        case .notice: return Theme.warning
        case .plain: return .primary
        case .gray, .busy: return .secondary
        }
    }
}

struct RowView: View {
    let row: Review.Row

    /// Tailscale-style row: a small gray label, the value under it, and a dot for trouble.
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: row.icon).foregroundStyle(iconColor).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.label).font(.caption).foregroundStyle(.secondary)
                    if row.style == .vmSays {
                        Text("VM says").font(.caption2.weight(.semibold)).foregroundStyle(Theme.warning)
                    }
                }
                Text(row.displayValue)
                    .font(row.isMono ? .system(.footnote, design: .monospaced) : .subheadline)
                    .fontWeight(.medium)
                    .foregroundStyle(valueColor)
                    .lineLimit(3)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if row.style == .warning || row.style == .danger { StatusDot(iconColor) }
        }
        .font(.subheadline)
        .padding(Theme.rowPadding)
    }

    private var iconColor: Color {
        switch row.style {
        case .danger: return Theme.danger
        case .warning: return Theme.warning
        default: return .secondary
        }
    }

    private var valueColor: Color {
        switch row.style {
        case .danger: return Theme.danger
        case .warning: return Theme.warning
        case .vmSays: return .secondary
        default: return .primary
        }
    }
}

/// The app icon as a view: a white signature on an orange tile.
public struct AppTile: View {
    let size: CGFloat
    public init(size: CGFloat) { self.size = size }
    public var body: some View {
        Image(systemName: "signature")
            .font(.system(size: size * 0.46, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Color.orange.gradient, in: RoundedRectangle(cornerRadius: size * 0.25, style: .continuous))
    }
}

private struct CardHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}
#endif
