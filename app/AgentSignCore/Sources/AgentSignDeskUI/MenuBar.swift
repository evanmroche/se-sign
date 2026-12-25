#if os(macOS)
import AgentSignCore
import AppKit
import Combine
import SwiftUI

/// The menu bar icon and its menu. `DeskMenu` decides what the menu says; this class draws it, and
/// does what a click asks for. "Show in menu bar" off removes the icon. The app keeps running.
@MainActor
public final class MenuBarController: NSObject, NSMenuDelegate {
    private let model: DeskModel
    private let iconDir: URL
    private let open: @MainActor (DeskPlace) -> Void
    private let openSettings: @MainActor () -> Void
    private let menu = NSMenu()
    private var item: NSStatusItem?
    private var headline: DeskHeadline?
    private var changes: AnyCancellable?
    /// Runs while the menu is open.
    private var clock: Timer?
    private lazy var drawer = MenuDrawer { [weak self] in self?.act($0) }

    public init(model: DeskModel, iconDir: URL, open: @escaping @MainActor (DeskPlace) -> Void, openSettings: @escaping @MainActor () -> Void) {
        self.model = model
        self.iconDir = iconDir
        self.open = open
        self.openSettings = openSettings
        super.init()
        menu.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged(_:)),
                                               name: UserDefaults.didChangeNotification, object: nil)
        changes = model.$snapshot.sink { [weak self] in self?.show(DeskHeadline($0)) }
        apply()
    }

    @objc nonisolated private func defaultsChanged(_ n: Notification) {
        // UserDefaults posts this on the thread that made the change.
        Task { @MainActor [weak self] in self?.apply() }
    }

    /// Adds or removes the icon to match "Show in menu bar".
    func apply() {
        let wanted = UserDefaults.standard.bool(forKey: DeskSettings.showMenuBarIconKey)
        if wanted, item == nil {
            let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            // The system keeps the place that the owner gave it.
            i.autosaveName = "AgentSignDesk"
            i.menu = menu
            item = i
            headline = nil
            show(DeskHeadline(model.snapshot))
        } else if !wanted, let i = item {
            NSStatusBar.system.removeStatusItem(i)
            item = nil
        }
    }

    /// The icon, its tooltip, and its label say the same.
    private func show(_ new: DeskHeadline) {
        guard let button = item?.button, new != headline else { return }
        headline = new
        button.image = Self.icon(new.icon, dir: iconDir)
        button.toolTip = new.label
        button.setAccessibilityLabel(new.label)
    }

    /// The template picture, 21x16 pt, from the app bundle, else from the desk's state folder, where an
    /// older install has only the first state. With no file at all: an SF Symbol.
    static func icon(_ icon: MenuBarIcon, dir: URL) -> NSImage? {
        let size = NSSize(width: 21, height: 16)
        for name in [icon.rawValue, MenuBarIcon.ready.rawValue] {
            let image = NSImage(size: size)
            for file in [name, "\(name)@2x"] {
                let url = Bundle.main.url(forResource: file, withExtension: "png") ?? dir.appendingPathComponent("\(file).png")
                guard let data = try? Data(contentsOf: url), let rep = NSBitmapImageRep(data: data) else { continue }
                rep.size = size
                image.addRepresentation(rep)
            }
            guard !image.representations.isEmpty else { continue }
            image.isTemplate = true
            return image
        }
        let symbol = NSImage(systemSymbolName: Symbols.key.rawValue, accessibilityDescription: nil)
        symbol?.isTemplate = true
        return symbol
    }

    // MARK: - The menu

    public func menuNeedsUpdate(_ menu: NSMenu) {
        model.actions.refresh()
        draw()
    }

    public func menuWillOpen(_ menu: NSMenu) {
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.draw() }
        }
        // An open menu runs its own mode of the run loop.
        RunLoop.main.add(t, forMode: .common)
        clock = t
    }

    public func menuDidClose(_ menu: NSMenu) {
        clock?.invalidate()
        clock = nil
    }

    private func draw() { drawer.draw(DeskMenu.rows(model.snapshot, now: Date()), in: menu) }

    private func act(_ action: MenuAction) {
        switch action {
        case .showRequest: model.actions.showRequest()
        case .open(let place): open(place)
        case .copy(let text): DeskPasteboard.copy(text)
        case .updateAll: model.actions.updateAll()
        case .checkUpdates:
            open(.updates)
            // The page says why, when this Mac cannot check.
            if model.snapshot.fleet.canUpdate, !model.snapshot.fleet.busy { model.actions.check() }
        case .settings: openSettings()
        case .quit: DeskQuit.quit(waiting: model.snapshot.waiting.count)
        }
    }
}

/// Puts rows into an NSMenu.
@MainActor
final class MenuDrawer: NSObject {
    private let act: @MainActor (MenuAction) -> Void

    init(act: @escaping @MainActor (MenuAction) -> Void) { self.act = act }

    private final class Box: NSObject {
        let row: MenuRow
        init(_ row: MenuRow) { self.row = row }
    }

    /// Changes only the items that differ, so an open menu keeps its selection while the time runs.
    func draw(_ rows: [MenuRow], in menu: NSMenu) {
        // An item with no action, such as "No keys", is off.
        menu.autoenablesItems = false
        let old = menu.items.map { ($0.representedObject as? Box)?.row }
        if old.count == rows.count, zip(old, rows).allSatisfy({ was, now in was.map { Self.sameKind($0, now) } ?? false }) {
            for (i, row) in rows.enumerated() where old[i] != row {
                if case .item(let new) = row { fill(menu.items[i], new) }
                menu.items[i].representedObject = Box(row)
            }
            return
        }
        menu.removeAllItems()
        for row in rows {
            let i: NSMenuItem
            switch row {
            case .separator: i = .separator()
            case .header(let title): i = .sectionHeader(title: title)
            case .item(let new):
                i = NSMenuItem(title: new.title, action: nil, keyEquivalent: new.key)
                fill(i, new)
            }
            i.representedObject = Box(row)
            menu.addItem(i)
        }
    }

    private static func sameKind(_ a: MenuRow, _ b: MenuRow) -> Bool {
        switch (a, b) {
        // An item that does something else is a new item, so a click never does what the old one said.
        case (.item(let a), .item(let b)): return a.action == b.action && a.key == b.key && (a.submenu == nil) == (b.submenu == nil)
        default: return a == b
        }
    }

    private func fill(_ i: NSMenuItem, _ row: MenuRow.Item) {
        i.title = row.title
        let font = NSFont.menuFont(ofSize: 0)
        i.attributedTitle = row.bold ? NSAttributedString(string: row.title, attributes: [.font: NSFont.boldSystemFont(ofSize: font.pointSize)]) : nil
        if #available(macOS 14.4, *) {
            i.subtitle = row.second
        } else if let second = row.second {
            let text = NSMutableAttributedString(string: row.title + "\n", attributes: [.font: font])
            text.append(NSAttributedString(string: second, attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                                                                        .foregroundColor: NSColor.secondaryLabelColor]))
            i.attributedTitle = text
        }
        i.badge = row.trailing.map { NSMenuItemBadge(string: $0) }
        i.image = row.mark.map(Self.image)
        #if compiler(>=6.4)
        // From macOS 27 on, a menu hides most pictures. These carry a state.
        if #available(macOS 27, *), row.mark != nil { i.preferredImageVisibility = .visible }
        #endif
        i.toolTip = row.help
        i.action = row.action == nil ? nil : #selector(clicked(_:))
        i.target = self
        i.isEnabled = row.action != nil || row.submenu != nil
        if let rows = row.submenu {
            let m = i.submenu ?? NSMenu(title: row.title)
            draw(rows, in: m)
            i.submenu = m
        }
    }

    @objc private func clicked(_ i: NSMenuItem) {
        guard case .item(let row)? = (i.representedObject as? Box)?.row, let action = row.action else { return }
        act(action)
    }

    /// The mark of the window, in the look that the menu has when it draws.
    private static func image(_ mark: MenuRow.Mark) -> NSImage {
        let size = NSSize(width: Theme.Size.leadColumn, height: Theme.Space.l)
        let image = NSImage(size: size, flipped: false) { _ in
            MainActor.assumeIsolated {
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                let view = MenuMark(mark: mark).frame(width: size.width, height: size.height).environment(\.colorScheme, dark ? .dark : .light)
                ImageRenderer(content: view).render { _, draw in draw(context) }
                return true
            }
        }
        // It must follow a change of the look.
        image.cacheMode = .never
        return image
    }
}

private struct MenuMark: View {
    let mark: MenuRow.Mark

    var body: some View {
        switch mark {
        case .status(let level): StatusMark(level, in: .menu)
        case .result(let result):
            Image(systemName: CardText.symbol(result)).font(TextRole.row.font()).foregroundStyle(color(CardText.tone(result)))
        }
    }

    private func color(_ tone: Tone) -> Color {
        switch tone {
        case .ok: return Theme.Dot.ok
        case .notice: return Theme.Dot.warning
        case .danger: return Theme.Dot.danger
        case .plain, .gray, .busy: return Theme.Dot.idle
        }
    }
}

/// Every way to quit by hand: the menu, the settings, and Command-Q. A restart for an update does not ask.
@MainActor
public enum DeskQuit {
    static func alert() -> NSAlert {
        let a = NSAlert()
        a.messageText = "A request waits. Quit anyway?"
        a.addButton(withTitle: "Quit")
        a.addButton(withTitle: "Cancel")
        return a
    }

    public static func quit(waiting: Int) {
        if waiting > 0 {
            NSApp.activate()
            guard alert().runModal() == .alertFirstButtonReturn else { return }
        }
        NSApp.terminate(nil)
    }
}
#endif
