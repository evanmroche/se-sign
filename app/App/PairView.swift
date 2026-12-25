import AgentSignCore
import SwiftUI

/// The last look before a pairing, with the state of the app.
struct PairView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.openURL) private var openURL
    let link: PairingLink

    var body: some View {
        FitSheet("Pair a relay") {
            PairForm(relay: link.name, address: PairProblem.address(link.url), device: model.home().deviceName, words: model.words,
                     needsKeys: !model.keys.isReady, pair: { await model.pair(link, deviceName: $0) }, showRelay: { rk in
                model.closeSheet()
                model.path = [.relay(rk)]
            }, openSettings: {
                if let u = URL(string: UIApplication.openSettingsURLString) { openURL(u) }
            }, scan: {
                model.closeSheet()
                model.screens.show(.scan, first: true)
            }, close: { model.closeSheet() })
        }
    }
}

/// The pairing link as text, for a server whose code the camera cannot see.
struct PasteForm: View {
    @Environment(\.dynamicTypeSize) private var size
    @State private var text: String
    let use: (PairingLink) -> Void
    let cancel: () -> Void

    /// `text`: how the form starts.
    init(text: String = "", use: @escaping (PairingLink) -> Void, cancel: @escaping () -> Void) {
        _text = State(initialValue: text)
        self.use = use
        self.cancel = cancel
    }

    private var result: Result<PairingLink, Error> { Result { try PairingLink(text) } }

    var body: some View {
        let link = try? result.get()
        let layout = size.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: Theme.Space.s)) : AnyLayout(HStackLayout(spacing: Theme.Size.buttonGap))
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            FieldNote("On your server, run:")
            CommandRow("sudo agent-sign pair")
            FormField("Paste the link that it shows.", text: $text, prompt: "agentsign://pair?...")
            if case .failure(let e) = result, !text.isEmpty {
                let why = PhoneText.badLink(e)
                FieldNote([why.fact, why.sentence].compactMap { $0 }.joined(separator: " "), isError: true)
            }
            layout {
                PasteControl { text = $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                SheetButton("Continue", isReady: link != nil) { if let link { use(link) } }
            }
            .padding(.top, Theme.Space.xs)
        }
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } }
    }
}

/// The paste button of iOS: a tap is the permission, so iOS asks no question. The one of SwiftUI does not
/// take the size and the colors of our buttons.
private struct PasteControl: UIViewRepresentable {
    let paste: (String) -> Void

    func makeCoordinator() -> Receiver { Receiver(paste) }

    func makeUIView(context: Context) -> UIPasteControl {
        let c = UIPasteControl.Configuration()
        c.displayMode = .labelOnly
        c.cornerStyle = .fixed
        c.cornerRadius = Theme.Radius.control
        c.baseForegroundColor = UIColor(Theme.Ink.primary)
        c.baseBackgroundColor = UIColor(Theme.Fill.neutral)
        let v = UIPasteControl(configuration: c)
        v.target = context.coordinator
        return v
    }

    func updateUIView(_ v: UIPasteControl, context: Context) { context.coordinator.took = paste }

    func sizeThatFits(_ size: ProposedViewSize, uiView: UIPasteControl, context: Context) -> CGSize? {
        CGSize(width: size.replacingUnspecifiedDimensions().width, height: Theme.Size.button)
    }

    final class Receiver: UIResponder {
        var took: (String) -> Void

        init(_ took: @escaping (String) -> Void) {
            self.took = took
            super.init()
            pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
        }

        override func paste(itemProviders: [NSItemProvider]) {
            _ = itemProviders.first { $0.canLoadObject(ofClass: NSString.self) }?.loadObject(ofClass: NSString.self) { text, _ in
                guard let text = text as? String else { return }
                DispatchQueue.main.async { self.took(text) }
            }
        }
    }
}

/// The end of a pairing after the setup.
struct PairedPage: View {
    let relay: String
    let hasKeysToInstall: Bool
    let install: () -> Void
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            PairedHeader(relay: relay, text: hasKeysToInstall ? InstallKeysPage.why : nil, role: .act)
            VStack(spacing: Theme.Space.s) {
                if hasKeysToInstall { SheetButton("Install the keys", action: install) }
                SheetButton("Done", hasKeysToInstall ? .neutral : .primary, action: done)
            }
        }
    }
}
