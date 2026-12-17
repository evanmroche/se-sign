#if os(macOS)
import AppKit
import Foundation
import SESignCore
import SwiftUI

/// The menu bar icon and its menu, in the style of Tailscale's: a status header, this device,
/// the relays, the keys, the YubiKey, the last requests, then the window, the toggles, and Quit.
/// "Show in menu bar" off removes the icon. The app keeps running.
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let state: DeskState
    private let updater: Updater
    private let iconDir: URL
    private let openWindow: @MainActor () -> Void
    private let menu = NSMenu()
    private var item: NSStatusItem?

    init(state: DeskState, updater: Updater, iconDir: URL, openWindow: @escaping @MainActor () -> Void) {
        self.state = state
        self.updater = updater
        self.iconDir = iconDir
        self.openWindow = openWindow
        super.init()
        menu.delegate = self
        // Items without an action stay enabled, so the header reads as normal text.
        menu.autoenablesItems = false
        NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged(_:)),
                                               name: UserDefaults.didChangeNotification, object: nil)
        apply()
    }

    @objc nonisolated private func defaultsChanged(_ n: Notification) {
        // UserDefaults posts this on the thread that made the change.
        Task { @MainActor [weak self] in self?.apply() }
    }

    /// Adds or removes the icon to match "Show in menu bar".
    func apply() {
        let show = UserDefaults.standard.bool(forKey: Theme.showMenuBarIconKey)
        if show, item == nil {
            let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            i.button?.image = Self.icon(dir: iconDir)
            i.button?.toolTip = "SE Sign Desk"
            i.menu = menu
            item = i
        } else if !show, let i = item {
            NSStatusBar.system.removeStatusItem(i)
            item = nil
        }
    }

    /// The white template glyph, 21x16 pt, with its 1x and 2x images. From the app bundle, else
    /// from the desk's state folder. Without either: an SF Symbol.
    static func icon(dir: URL) -> NSImage? {
        let size = NSSize(width: 21, height: 16)
        let image = NSImage(size: size)
        for name in ["MenuBarIcon", "MenuBarIcon@2x"] {
            let url = Bundle.main.url(forResource: name, withExtension: "png") ?? dir.appendingPathComponent("\(name).png")
            guard let data = try? Data(contentsOf: url), let rep = NSBitmapImageRep(data: data) else { continue }
            rep.size = size
            image.addRepresentation(rep)
        }
        guard !image.representations.isEmpty else {
            let s = NSImage(systemSymbolName: "signature", accessibilityDescription: "SE Sign Desk")
            s?.isTemplate = true
            return s
        }
        image.isTemplate = true
        image.accessibilityDescription = "SE Sign Desk"
        return image
    }

    // MARK: - The menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        state.refresh()
        menu.removeAllItems()
        let status = state.status
        menu.addItem(header("SE Sign: \(status.text)", dot: DeskState.color(status.level)))
        menu.addItem(plain("This device: \(state.device)"))
        menu.addItem(.separator())

        menu.addItem(submenu("Relays", items: relayItems()))
        menu.addItem(submenu("Keys", items: keyItems()))
        let yk = state.yubiKeyPlugged
        let ykItem = plain(yk ? "YubiKey: plugged in" : "YubiKey: not plugged in")
        ykItem.image = Self.dot(NSColor(yk ? Theme.online : Theme.idle))
        menu.addItem(ykItem)
        menu.addItem(submenu("Recent requests", items: recentItems()))
        menu.addItem(.separator())

        menu.addItem(action("Open SE Sign Desk\u{2026}", #selector(openAction), key: "o"))
        menu.addItem(action("Settings\u{2026}", #selector(openAction), key: ","))
        menu.addItem(.separator())
        let details = action("Show details", #selector(toggleDetails))
        details.state = UserDefaults.standard.bool(forKey: Theme.showDetailsKey) ? .on : .off
        menu.addItem(details)
        let icon = action("Show in menu bar", #selector(toggleIcon))
        icon.state = UserDefaults.standard.bool(forKey: Theme.showMenuBarIconKey) ? .on : .off
        menu.addItem(icon)
        let auto = action("Install updates automatically", #selector(toggleAutoUpdate))
        auto.state = UserDefaults.standard.bool(forKey: Updater.autoKey) ? .on : .off
        auto.isEnabled = updater.canUpdate
        if !updater.canUpdate { auto.toolTip = updater.unavailableReason }
        menu.addItem(auto)
        let check = action("Check for updates\u{2026}", #selector(checkUpdates))
        check.isEnabled = updater.canUpdate && !updater.busy
        menu.addItem(check)
        if let c = updater.available {
            let install = action("Install commit \(UpdateLogic.short(c)) and restart", #selector(installUpdate))
            install.isEnabled = !updater.busy
            menu.addItem(install)
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit SE Sign Desk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    private func relayItems() -> [NSMenuItem] {
        guard !state.relays.isEmpty else { return [disabled("No relays paired")] }
        var items: [NSMenuItem] = []
        for r in state.relays {
            let i = copyItem(r.name, copies: r.url)
            i.image = Self.dot(NSColor(DeskState.color(reachable: r.reachable)))
            i.toolTip = "\(DeskState.reachText(r.reachable)). Click to copy the URL."
            items.append(i)
            items.append(detail(r.url, copies: r.url))
        }
        return items
    }

    private func keyItems() -> [NSMenuItem] {
        var items: [NSMenuItem] = state.keys.isEmpty ? [disabled("No keys paired")] : []
        for k in state.keys {
            let i = copyItem("\(k.name) (\(k.source))", copies: k.fingerprint)
            i.toolTip = "Click to copy the fingerprint."
            items.append(i)
            items.append(detail(k.fingerprint, copies: k.fingerprint))
        }
        // The menu only shows the keys. The window adds and deletes them.
        items.append(.separator())
        items.append(action("Manage keys\u{2026}", #selector(openAction)))
        return items
    }

    private func recentItems() -> [NSMenuItem] {
        let last = state.recent.suffix(10).reversed()
        guard !last.isEmpty else { return [disabled("No requests yet")] }
        let full = UserDefaults.standard.bool(forKey: Theme.showDetailsKey)
        return last.map { r in
            let i = copyItem("\(r.timeText)  \(full ? r.line : r.summary)", copies: r.line)
            i.image = Self.dot(NSColor(r.color))
            i.toolTip = r.line
            return i
        }
    }

    // MARK: - Item helpers

    private func header(_ title: String, dot: Color) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0).bold])
        i.image = Self.dot(NSColor(dot))
        return i
    }

    private func submenu(_ title: String, items: [NSMenuItem]) -> NSMenuItem {
        let i = plain(title)
        let m = NSMenu(title: title)
        m.autoenablesItems = false
        for x in items { m.addItem(x) }
        i.submenu = m
        return i
    }

    private func plain(_ title: String) -> NSMenuItem {
        NSMenuItem(title: title, action: nil, keyEquivalent: "")
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = plain(title)
        i.isEnabled = false
        return i
    }

    private func action(_ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        i.target = self
        return i
    }

    private func copyItem(_ title: String, copies value: String) -> NSMenuItem {
        let i = action(title, #selector(copyValue(_:)))
        i.representedObject = value
        return i
    }

    /// A second, indented line in small monospaced gray text. Click copies it.
    private func detail(_ text: String, copies value: String) -> NSMenuItem {
        let i = copyItem(text, copies: value)
        i.indentationLevel = 1
        i.attributedTitle = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        return i
    }

    /// A round status dot for a menu item.
    static func dot(_ color: NSColor) -> NSImage {
        let img = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { r in
            color.setFill()
            NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        return img
    }

    // MARK: - Actions

    @objc private func openAction() { openWindow() }

    @objc private func copyValue(_ sender: NSMenuItem) {
        if let s = sender.representedObject as? String { DeskState.copy(s) }
    }

    @objc private func toggleDetails() {
        let d = UserDefaults.standard
        d.set(!d.bool(forKey: Theme.showDetailsKey), forKey: Theme.showDetailsKey)
    }

    @objc private func toggleIcon() {
        let d = UserDefaults.standard
        let show = !d.bool(forKey: Theme.showMenuBarIconKey)
        d.set(show, forKey: Theme.showMenuBarIconKey)
        apply()
        // With the icon gone, the window is the way back: show it, with the toggle in Settings.
        if !show { openWindow() }
    }

    @objc private func toggleAutoUpdate() {
        let d = UserDefaults.standard
        d.set(!d.bool(forKey: Updater.autoKey), forKey: Updater.autoKey)
    }

    /// Shows the window, where the result and "Install and restart" appear.
    @objc private func checkUpdates() {
        openWindow()
        Task { await updater.check() }
    }

    @objc private func installUpdate() {
        guard let r = updater.available else { return }
        Task { await updater.install(r) }
    }
}

private extension NSFont {
    var bold: NSFont { NSFontManager.shared.convert(self, toHaveTrait: .boldFontMask) }
}
#endif
