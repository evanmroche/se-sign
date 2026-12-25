#if os(macOS) && DEBUG
import AgentSignCore
import AppKit
import SwiftUI

final class SettingsSamples: SampleSet {
    override var samples: [Sample] {
        [
            settings("settings.general", .general, ends: ["other devices only."]),
            settings("settings.general.shortcuttaken", .general, on: [DeskSettings.shortcutKey: true], taken: true,
                     ends: ["Show request in the menu."]),
            settings("settings.yubikey", .yubiKey, on: [DeskSettings.allowYubiKeyDeleteKey: true], ends: ["12345678", "cannot be undone."]),
            settings("settings.yubikey.noykman", .yubiKey, ends: ["Install ykman first."]) { $0 = .init(count: 1, hasYkman: false) },
            settings("settings.yubikey.two", .yubiKey, ends: ["delete keys."]) { $0 = .init(count: 2, hasYkman: true) },
            settings("settings.yubikey.out", .yubiKey, ends: ["Not plugged in"]) { $0 = .init(hasYkman: true) },
        ]
    }

    private func settings(_ id: String, _ tab: SettingsTab, on: [String: Bool] = [:], taken: Bool = false, ends: [String],
                          _ change: (inout DeskSnapshot.YubiKeyInfo) -> Void = { _ in }) -> Sample {
        var desk = DeskSnapshot.sampleReady
        desk.device = "mac-desk"
        change(&desk.yubiKey)
        let page = SettingsView(model: DeskModel(desk), shortcut: Self.shortcut(taken: taken), tab: tab, open: { _ in })
        // As the real window: as high as the page.
        let height = NSHostingView(rootView: page).fittingSize.height
        return Sample(id, .window(SettingsView.width, height), settings: on, ends: ends) { page.background(SampleToolbar(tab: tab)) }
    }

    static func page(_ phone: PhoneWay) -> SettingsView {
        var desk = DeskSnapshot.sampleReady
        desk.fleet.phone = phone
        return SettingsView(model: DeskModel(desk), shortcut: shortcut(taken: false), tab: .phone, open: { _ in })
    }

    /// It registers nothing.
    private static func shortcut(taken: Bool) -> RequestShortcut {
        final class Fixed: UserDefaults {
            var on = false
            override func bool(forKey key: String) -> Bool { on }
        }
        let d = Fixed()
        d.on = taken
        return RequestShortcut(defaults: d, listen: { _ in nil }, pressed: {})
    }
}

/// Gives the window of a sample the title and the tabs of the settings window.
struct SampleToolbar: NSViewRepresentable {
    let tab: SettingsTab

    final class View: NSView {
        var toolbar: SettingsToolbar?
        override func viewDidMoveToWindow() {
            guard let window else { return }
            window.title = SettingsWindowController.title
            toolbar?.attach(to: window)
        }
    }

    func makeNSView(context: Context) -> View {
        let v = View()
        v.toolbar = SettingsToolbar(selected: tab) { _ in }
        return v
    }

    func updateNSView(_ v: View, context: Context) {}
}
#endif
