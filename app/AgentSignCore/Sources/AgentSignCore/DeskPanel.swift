#if os(macOS)
import AppKit
import SwiftUI

/// The desk's approval window: the same card as the iPhone's notification, drawn in SwiftUI in a
/// floating panel. Esc and the close button deny. A card that times out answers nothing.
public struct DeskCardView: View {
    public enum Mode { case ask, refused(String), pin(String) }

    @State private var review: Review
    let mode: Mode
    let hint: String
    let onAnswer: (Bool) -> Void
    /// Pins the unknown host key under a name and returns the review checked again, or nil.
    let onTrust: ((String) -> Review?)?
    @State private var hostName: String
    /// Called after the card's size may have changed (a trust adds or removes rows).
    var onResize: (() -> Void)?
    /// For .pin: called with the PIN on "Unlock and approve".
    var onPIN: ((String) -> Void)?
    @State private var pin = ""
    @FocusState private var pinFocused: Bool
    /// The time picked on the card, for methods that offer one ("One time" first).
    @State private var duration: Int?
    /// Called with the picked time when it changes, and once when the card shows.
    var onDuration: ((Int) -> Void)?

    public init(review: Review, mode: Mode, hint: String, onAnswer: @escaping (Bool) -> Void,
                onTrust: ((String) -> Review?)? = nil, onResize: (() -> Void)? = nil,
                onPIN: ((String) -> Void)? = nil, onDuration: ((Int) -> Void)? = nil, duration: Int? = nil) {
        _review = State(initialValue: review)
        // A time picked on an earlier card for this request (before the PIN card) stays picked.
        _duration = State(initialValue: duration.flatMap { review.durations.contains($0) ? $0 : nil } ?? review.durations.first)
        self.onDuration = onDuration
        _hostName = State(initialValue: review.suggestedHostName ?? "")
        self.mode = mode
        self.hint = hint
        self.onAnswer = onAnswer
        self.onTrust = onTrust
        self.onResize = onResize
        self.onPIN = onPIN
    }

    /// The shared "Show details" setting. Off: the first rows, the caller, every warning, and the
    /// first two message lines. On: every row and the whole message.
    @AppStorage(Theme.showDetailsKey) private var showDetails = false
    /// True when the card is drawn to an image, not shown in a window.
    @Environment(\.deskCardSnapshot) private var snapshot

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            rows
            if case .ask = mode, review.unknownHostKey != nil, onTrust != nil { trustRow }
            if !review.body.isEmpty {
                GroupedList {
                    Text(review.visibleBody(showDetails: showDetails).joined(separator: "\n"))
                        .font(.callout).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(Theme.rowPadding)
                }
            }
            if review.hasDetails {
                HStack {
                    DetailsToggle(on: $showDetails)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4)
            }
            if !review.durations.isEmpty, showsPicker { durationPicker }
            footer
        }
        .padding(18)
        .frame(width: 460)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairline))
        // The toggle adds or removes rows: fit the panel to the card again.
        .onChange(of: showDetails) { _, _ in DispatchQueue.main.async { onResize?() } }
    }

    private var statusColor: Color {
        switch mode {
        case .ask: return Theme.online
        case .pin: return Theme.warning
        case .refused: return Theme.danger
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            DeskTile(size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(review.kindLabel).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Text(review.title).font(.headline).lineLimit(2)
            }
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                StatusDot(statusColor)
                Text(review.relayName).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var rows: some View {
        let shown = review.visibleRows(showDetails: showDetails)
        if !shown.isEmpty {
            GroupedList {
                ForEach(Array(shown.enumerated()), id: \.offset) { i, row in
                    if i > 0 { Rectangle().fill(Theme.hairline).frame(height: 1).padding(.leading, 44) }
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: row.icon).foregroundStyle(iconColor(row.style)).frame(width: 22)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.label).foregroundStyle(.secondary)
                            if row.style == .vmSays {
                                Text("VM says").font(.caption2.weight(.medium)).foregroundStyle(Theme.warning)
                            }
                        }
                        .frame(width: 76, alignment: .leading)
                        Text(row.displayValue)
                            .font(row.isMono ? .system(.callout, design: .monospaced) : .callout)
                            .fontWeight(.medium)
                            .foregroundStyle(valueColor(row.style))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(Theme.rowPadding)
                }
            }
        }
    }

    /// Names an unknown host, so later logins to it show its name in green.
    private var trustRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.shield").foregroundStyle(.secondary).frame(width: 22)
            TextField("Host name", text: $hostName)
                .textFieldStyle(.roundedBorder)
                .onSubmit(trust)
            Button(action: trust) {
                Text(hostName.isEmpty ? "Trust host" : "Trust as \u{201C}\(hostName)\u{201D}").lineLimit(1)
            }
            .disabled(hostName.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 12)
    }

    private var showsPicker: Bool {
        switch mode {
        case .ask, .pin: return true
        case .refused: return false
        }
    }

    /// One button per time, like the iPhone card. "One time" is selected first.
    private var durationPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel("Allow for")
            HStack(spacing: 6) {
                ForEach(review.durations, id: \.self) { d in
                    let on = duration == d
                    Button {
                        duration = d
                        onDuration?(d)
                    } label: {
                        Text(Review.durationLabel(d)).font(.callout.weight(.semibold)).frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .foregroundStyle(on ? Color.white : Color.primary)
                            .background(on ? Theme.accent : Theme.surface,
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(on ? Color.clear : Theme.hairline))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .onAppear { if let d = duration { onDuration?(d) } }
    }

    private func submitPIN() {
        // Text that cannot be a PIN must not cost one of the YubiKey's 3 tries.
        guard DeskKeyRules.isPlausiblePIN(pin) else { return }
        let p = pin
        pin = ""
        onPIN?(p)
    }

    private func trust() {
        let name = hostName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.count <= 64, let again = onTrust?(name) else { return }
        review = again
        DispatchQueue.main.async { onResize?() }
    }

    /// The neutral fill of Deny and OK.
    private var neutral: Color { Color.primary.opacity(0.07) }

    @ViewBuilder private var footer: some View {
        switch mode {
        case .refused(let why):
            HStack(spacing: 10) {
                Image(systemName: "xmark.octagon.fill").foregroundStyle(Theme.danger)
                Text("Refused: \(why)").font(.callout.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { onAnswer(false) } label: { Text("OK").foregroundStyle(.primary) }
                    .buttonStyle(CardButton(fill: neutral))
                    .frame(width: 90)
                    .keyboardShortcut(.cancelAction)
            }
        case .pin(let note):
            VStack(alignment: .leading, spacing: 8) {
                if !note.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        StatusDot(note.hasPrefix("That did not work") ? Theme.danger : Theme.warning)
                        Text(note).font(.callout.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 8) {
                    Image(systemName: "key.fill").foregroundStyle(.secondary).frame(width: 22)
                    // A secure field: the PIN is never shown, and it goes to ssh-add through a pipe.
                    if snapshot {
                        // ImageRenderer cannot draw an AppKit text field, so a preview gets a drawn one.
                        Text("YubiKey PIN").font(.callout).foregroundStyle(.tertiary)
                            .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                            .padding(.horizontal, 6)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Theme.hairline))
                    } else {
                        SecureField("YubiKey PIN", text: $pin)
                            .textFieldStyle(.roundedBorder)
                            .focused($pinFocused)
                            .onSubmit(submitPIN)
                    }
                }
                HStack(spacing: 10) {
                    Button { onAnswer(false) } label: {
                        Text("Deny").foregroundStyle(.primary)
                    }
                    .buttonStyle(CardButton(fill: neutral))
                    .keyboardShortcut(.cancelAction)
                    Button(action: submitPIN) {
                        Label("Unlock and approve", systemImage: "key.fill").foregroundStyle(.white)
                    }
                    .buttonStyle(CardButton(fill: Theme.accent))
                    .disabled(!DeskKeyRules.isPlausiblePIN(pin))
                }
                Text("Then touch the YubiKey. Return approves, Esc denies.").font(.caption).foregroundStyle(.secondary)
            }
            // Not at once: what the owner was typing in another app must not land in the field.
            .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { pinFocused = true } }
        case .ask:
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Button { onAnswer(false) } label: {
                        Text("Deny").foregroundStyle(.primary)
                    }
                    .buttonStyle(CardButton(fill: neutral))
                    .keyboardShortcut(.cancelAction)
                    Button { onAnswer(true) } label: {
                        Label("Approve", systemImage: hint.contains("Touch ID") ? "touchid" : "key.fill").foregroundStyle(.white)
                    }
                    .buttonStyle(CardButton(fill: Theme.accent))
                    // Return approves and Esc denies. Safe: the key still needs a YubiKey touch or
                    // Touch ID after Approve.
                    .keyboardShortcut(.defaultAction)
                }
                Text(hint + " Return approves, Esc denies.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func iconColor(_ s: Review.Row.Style) -> Color {
        s == .danger ? Theme.danger : (s == .warning ? Theme.warning : .secondary)
    }
    private func valueColor(_ s: Review.Row.Style) -> Color {
        switch s {
        case .danger: return Theme.danger
        case .warning: return Theme.warning
        case .vmSays: return .secondary
        default: return .primary
        }
    }
}

/// A large rounded button, drawn in SwiftUI so it looks the same in the window and in rendered
/// previews.
struct CardButton: ButtonStyle {
    let fill: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 36)
            .background(fill.opacity(configuration.isPressed ? 0.7 : 1),
                        in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// The app icon as a view: a white signature on an orange tile, as on the iPhone.
public struct DeskTile: View {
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

/// Shows the card in a floating panel on the main thread and waits for the answer. Call it from a
/// background thread: the desk polls off the main thread while AppKit runs on it. One card at a
/// time: DeskSigner sees to that.
public final class PanelApprover: DeskApprover {
    private let usesPassword: (String) -> Bool

    /// `usesPassword`: true for the name of a Mac key that the login password guards.
    public init(usesPassword: @escaping (String) -> Bool = { _ in false }) { self.usesPassword = usesPassword }
    /// Closes the card on screen, on the main thread. Set while a card is up.
    private var closeCurrent: (() -> Void)?
    private var trustHandler: ((String) -> Review?)?
    /// The time picked on the last card. Written on the main thread before the card answers.
    private var picked: Int?

    /// The request `picked` belongs to.
    private var pickedFor: String?

    public func pickedDuration() -> Int? { picked }

    /// A card for a new request forgets the time picked for the last one. A PIN card that
    /// follows the Approve card of the same request keeps it.
    private func forget(unless id: String) {
        if pickedFor != id { picked = nil }
        pickedFor = id
    }

    public func offerTrust(_ handler: ((String) -> Review?)?) { trustHandler = handler }

    public func ask(_ review: Review, request: SignRequest, timeout: TimeInterval) -> DeskAnswer {
        var hint = "Approve, then touch the YubiKey."
        if request.key.hasPrefix("mac-") {
            hint = usesPassword(request.key) ? "Approve, then enter the login password." : "Approve, then use Touch ID."
        }
        if let others = request.others, !others.isEmpty {
            hint += " Also on \(others.map { ShownText.clean($0) }.joined(separator: ", "))."
        }
        forget(unless: request.id)
        return show(review, mode: .ask, hint: hint, timeout: timeout)
    }

    public func dismiss() {
        DispatchQueue.main.async { [weak self] in self?.closeCurrent?() }
    }

    public func askPIN(_ review: Review, request: SignRequest, timeout: TimeInterval, note: String) -> DeskPINAnswer {
        forget(unless: request.id)
        var got: String?
        switch show(review, mode: .pin(note), hint: "", timeout: timeout, pin: { got = $0 }) {
        case .approved: return got.map { .pin($0) } ?? .timedOut
        case .denied: return .denied
        case .timedOut: return .timedOut
        }
    }

    public func tellRefused(_ review: Review, reason: String) {
        _ = show(review, mode: .refused(reason), hint: "", timeout: 30)
    }

    private func show(_ review: Review, mode: DeskCardView.Mode, hint: String, timeout: TimeInterval,
                      pin: ((String) -> Void)? = nil) -> DeskAnswer {
        let done = DispatchSemaphore(value: 0)
        // Written on the main thread only, and read after it is done.
        var answer = DeskAnswer.timedOut
        // The PIN card follows the Approve card of the same request: it starts on the time
        // picked there.
        let start = picked
        var panel: NSPanel?
        DispatchQueue.main.async {
            let finish: (DeskAnswer) -> Void = { a in
                guard panel != nil else { return }
                answer = a
                panel?.orderOut(nil)
                panel = nil
                self.closeCurrent = nil
                done.signal()
            }
            var resize: (() -> Void)?
            let view = DeskCardView(review: review, mode: mode, hint: hint, onAnswer: { finish($0 ? .approved : .denied) },
                                    onTrust: self.trustHandler, onResize: { resize?() },
                                    onPIN: { p in pin?(p); finish(.approved) },
                                    onDuration: { self.picked = $0 }, duration: start)
            let host = NSHostingView(rootView: view)
            let p = DeskNSPanel(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                // Borderless: only the card shows, with no title bar buttons. Deny,
                                // Esc, and the timeout close it.
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            p.onClose = { finish(.denied) }
            self.closeCurrent = { finish(.timedOut) }
            p.isMovableByWindowBackground = true
            p.isOpaque = false
            p.backgroundColor = .clear
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.hasShadow = true
            p.contentView = host
            p.setContentSize(host.fittingSize)
            resize = { [weak p, weak host] in
                guard let p, let host else { return }
                var f = p.frame
                let size = host.fittingSize
                f.origin.y += f.size.height - size.height
                f.size = size
                p.setFrame(f, display: true)
            }
            p.center()
            panel = p
            NSApp.activate(ignoringOtherApps: true)
            p.makeKeyAndOrderFront(nil)
            // No field starts focused, so Return reaches Approve, not the host name field. The
            // PIN card focuses its PIN field itself, a moment later.
            DispatchQueue.main.async { p.makeFirstResponder(nil) }
        }
        // No answer in time is not a Deny. An answer in the last moment still counts.
        if done.wait(timeout: .now() + timeout) == .timedOut {
            DispatchQueue.main.sync {
                guard panel != nil else { return }
                panel?.orderOut(nil)
                panel = nil
                self.closeCurrent = nil
            }
        }
        return answer
    }
}

/// A panel that can take keyboard focus (for Esc), and reports its close button as Deny.
final class DeskNSPanel: NSPanel {
    var onClose: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func close() {
        onClose?()
        super.close()
    }
}

private struct DeskCardSnapshotKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// True when a card is drawn to an image (previews and tests).
    var deskCardSnapshot: Bool {
        get { self[DeskCardSnapshotKey.self] }
        set { self[DeskCardSnapshotKey.self] = newValue }
    }
}

/// Renders the card to a PNG, for previews and tests.
@MainActor
public enum DeskCardRenderer {
    public static func png(_ review: Review, mode: DeskCardView.Mode, hint: String, showDetails: Bool = false) -> Data? {
        // A private store, so a preview never changes the owner's "Show details" setting.
        let store = UserDefaults(suiteName: "agent-sign-desk-preview") ?? .standard
        store.set(showDetails, forKey: Theme.showDetailsKey)
        let r = ImageRenderer(content: DeskCardView(review: review, mode: mode, hint: hint, onAnswer: { _ in })
            .defaultAppStorage(store)
            .environment(\.deskCardSnapshot, true)
            .environment(\.colorScheme, .dark).padding(24).background(Color.black.opacity(0.85)))
        r.scale = 2
        guard let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }
}
#endif
