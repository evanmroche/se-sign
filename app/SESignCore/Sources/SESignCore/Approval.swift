#if canImport(UIKit)
import SwiftUI
import UIKit

/// Loads, checks, and answers one request. The content extension and the app both use it.
@MainActor
public final class ApprovalController: ObservableObject {
    public enum Phase: Equatable { case idle, working, approved, denied, failed(String) }

    @Published public private(set) var review: Review?
    @Published public private(set) var request: SignRequest?
    @Published public private(set) var loadError: String?
    @Published public var phase: Phase = .idle
    /// The time picked on the card, for methods that offer one. The shortest by default.
    @Published public var duration: Int?

    public let relay: Relay
    public let requestID: String
    /// Called when the card is done (approved or denied), so the host can close it.
    public var onFinished: (() -> Void)?

    public init(relay: Relay, requestID: String, cached: SignedResponse? = nil) {
        self.relay = relay
        self.requestID = requestID
        // A cached response (from the service extension) shows at once, after its signature checks.
        if let cached, cached.verify(with: relay), let r = try? cached.request(), r.id == requestID {
            show(r)
        }
    }

    public convenience init(relay: Relay, request: SignRequest) {
        self.init(relay: relay, requestID: request.id)
        show(request)
    }

    /// When the request's content first showed. Approve waits a moment after that.
    private var shownAt = Date.distantPast

    private func show(_ r: SignRequest) {
        // Only the request this card was opened for.
        guard r.id == requestID else {
            loadError = "The relay answered with another request. Refused."
            return
        }
        // Once a request is on screen, a later fetch may change only its state. A relay that
        // swaps the content just before Approve is refused (security review M1).
        if let cur = request, cur.key != r.key || cur.data != r.data || cur.publicKey != r.publicKey
            || cur.payload != r.payload || cur.binds != r.binds || cur.rk != r.rk || cur.caller != r.caller {
            review?.status = .refused("The relay changed this request")
            return
        }
        if request == nil { shownAt = Date() }
        request = r
        let v = Checks.review(r, relay: relay, context: Store.checkContext())
        review = v
        if let d = duration, v.durations.contains(d) { return }
        duration = v.durations.first
    }

    /// Fetches the request again, so the card shows its current state.
    public func refresh() async {
        do {
            let signed = try await RelayClient(relay: relay).fetch(requestID)
            show(try signed.request())
            loadError = nil
        } catch {
            if review == nil { loadError = "\(error)" }
        }
    }

    public func approve() {
        guard let r = request, let review, review.status == .approvable else { return }
        if case .working = phase { return }
        // No approval in the first second after the content appears, so a late swap cannot
        // land under a tap that was meant for something else.
        guard Date().timeIntervalSince(shownAt) > 1 else { return }
        guard let check = Checks.check(for: r.key) else { return }
        phase = .working
        let relay = relay
        let duration = duration
        Task {
            do {
                guard let data = Data(base64Encoded: r.data) else { throw KeyError("bad data") }
                // The Secure Enclave shows Face ID here. It runs off the main thread.
                let sig = try await Task.detached(priority: .userInitiated) {
                    try check.answer(request: r, data: data, relay: relay, duration: duration)
                }.value
                let after = try await RelayClient(relay: relay).answer(r.id, approve: true, signature: sig)
                show(after)
                phase = after.state == "approved" ? .approved : .failed("The relay says: \(after.state)")
                let forTime = duration.map { " for \(ApprovalCard.label($0))" } ?? ""
                Store.log("Approved \(review.kindLabel.lowercased()) \(review.title)\(forTime) (\(relay.name))")
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                if after.state == "approved" { finish(after: 1.2) }
            } catch let e as RelayError where e.status == 409 {
                if let cur = e.current { show(cur) }
                if let res = e.current?.result, res.hasPrefix("approved on ") || res.hasPrefix("denied on ") {
                    phase = .failed("Already \(res).")
                } else {
                    phase = .failed("This request was already answered or expired.")
                }
            } catch {
                phase = .failed("\(error)")
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    public func deny() {
        guard let r = request else { return }
        phase = .working
        Task {
            do {
                let after = try await RelayClient(relay: relay).answer(r.id, approve: false)
                show(after)
            } catch {
                // A deny that does not reach the relay still ends in a timeout there. Nothing is signed.
            }
            phase = .denied
            Store.log("Denied \(review?.kindLabel.lowercased() ?? "request") \(review?.title ?? "") (\(relay.name))")
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            finish(after: 0.9)
        }
    }

    /// Pins the unknown host key under a name the owner chose, then runs the checks again.
    public func trust(as name: String) {
        guard let fp = review?.unknownHostKey, !name.isEmpty, let r = request else { return }
        var pins = Store.hostPins
        pins[fp] = name
        Store.hostPins = pins
        show(r)
    }

    private func finish(after s: Double) {
        Task {
            try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000))
            onFinished?()
        }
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

    public init(model: ApprovalController, onHeight: ((CGFloat) -> Void)? = nil) {
        self.model = model
        self.onHeight = onHeight
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let v = model.review {
                header(v)
                rows(v)
                if let others = model.request?.others, !others.isEmpty {
                    // Another device was asked too: an answer there ends this request.
                    Label("Also asked: \(others.joined(separator: ", ")). The first answer wins.", systemImage: "rectangle.stack")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !v.body.isEmpty { messageBody(v.visibleBody(showDetails: showDetails)) }
                if v.hasDetails { DetailsToggle(on: $showDetails) }
                if v.unknownHostKey != nil, v.status == .approvable, model.phase == .idle { trustButton }
                if !v.durations.isEmpty, v.status == .approvable, model.phase == .idle || isFailed { durationPicker(v) }
                footer(v)
            } else if let err = model.loadError {
                Label(err, systemImage: "wifi.exclamationmark").font(.subheadline).foregroundStyle(Theme.danger)
            } else {
                HStack(spacing: 10) { ProgressView(); Text("Fetching the request").foregroundStyle(.secondary) }
                    .frame(minHeight: 60)
            }
        }
        .padding(16)
        .fixedSize(horizontal: false, vertical: true)
        .background(GeometryReader { g in Color.clear.preference(key: CardHeightKey.self, value: g.size.height) })
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onPreferenceChange(CardHeightKey.self) { h in onHeight?(h) }
        .animation(.snappy(duration: 0.25), value: model.phase)
        .animation(.snappy(duration: 0.2), value: showDetails)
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
                Text(v.title).font(.headline).lineLimit(2)
            }
            Spacer(minLength: 0)
            // The relay's name: it has no row of its own.
            HStack(spacing: 6) {
                StatusDot(statusColor(v))
                Text(v.relayName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }

    /// Green when the request can be approved, red when refused, gray when it ended.
    private func statusColor(_ v: Review) -> Color {
        switch v.status {
        case .approvable: return Theme.online
        case .refused: return Theme.danger
        case .finished: return Theme.idle
        }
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
                Text("Open SE Sign to name this host.").foregroundStyle(.secondary)
            }
        }
        .font(.subheadline.weight(.semibold))
        .tint(Theme.accent)
    }

    static var inExtension: Bool { Bundle.main.bundlePath.hasSuffix(".appex") }

    @ViewBuilder private func footer(_ v: Review) -> some View {
        switch (v.status, model.phase) {
        case (.refused(let why), _):
            status("xmark.octagon.fill", "Refused: \(why)", Theme.danger)
        case (_, .approved):
            status("checkmark.seal.fill", "Signed and sent", Theme.online)
        case (_, .denied):
            status("xmark.circle.fill", "Denied. Nothing was signed.", .secondary)
        case (.finished(let s), _):
            status("clock", s, .secondary)
        case (.approvable, .working):
            status("faceid", "Waiting for Face ID", .secondary, spinning: true)
        case (.approvable, .failed(let msg)):
            VStack(alignment: .leading, spacing: 10) {
                status("exclamationmark.triangle.fill", msg, Theme.danger)
                buttons
            }
        case (.approvable, .idle):
            buttons
        }
    }

    private var isFailed: Bool { if case .failed = model.phase { return true } else { return false } }

    /// "15 min", "1 h", "4 h", "8 h".
    public static func label(_ seconds: Int) -> String { Review.durationLabel(seconds) }

    /// One button per time, like a segmented control. Buttons work in a notification view,
    /// where menus may not open.
    private func durationPicker(_ v: Review) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel("Allow for")
            HStack(spacing: 6) {
                ForEach(v.durations, id: \.self) { d in
                    let on = model.duration == d
                    Button { model.duration = d } label: {
                        Text(Self.label(d)).font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .foregroundStyle(on ? Color.white : Color.primary)
                            .background(on ? Theme.accent : Color(.tertiarySystemFill),
                                        in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 10) {
            Button { model.deny() } label: { Text("Deny").frame(maxWidth: .infinity) }
                .buttonStyle(.bordered)
                .tint(Color.primary)
            Button { model.approve() } label: {
                Label("Approve", systemImage: "faceid")
                    .frame(maxWidth: .infinity)
            }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
        }
        .controlSize(.large)
        .fontWeight(.semibold)
    }

    private func status(_ icon: String, _ text: String, _ color: Color, spinning: Bool = false) -> some View {
        HStack(spacing: 10) {
            if spinning { ProgressView() } else { Image(systemName: icon).font(.title3) }
            Text(text).font(.subheadline.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .foregroundStyle(color)
        .frame(minHeight: 50)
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
                Text(row.value)
                    .font(row.style == .mono || row.label == "Host key" ? .system(.footnote, design: .monospaced) : .subheadline)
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
