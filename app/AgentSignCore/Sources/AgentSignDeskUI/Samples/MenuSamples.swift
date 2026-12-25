#if os(macOS) && DEBUG
import AgentSignCore
import AppKit
import SwiftUI

/// The real menu, opened outside of the screen, and the real icons.
final class MenuSamples: SampleSet {
    override var samples: [Sample] {
        [
            menu("menu.ready", ends: ["Quit Agent Sign Desk"]) { _ in },
            menu("menu.waiting", ends: ["unknown host as root", "pod timer drift"]) { $0.waiting = Self.waiting },
            menu("menu.waitingtrouble", ends: ["Pair again..."]) { s in
                s.waiting = [Self.waiting[0]]
                s.relays[1].unpaired = true
            },
            menu("menu.offline", ends: ["Try again"]) { $0.relays[0].reachable = false },
            menu("menu.norelay", ends: ["Set up..."]) { s in
                s.relays = []
                s.keys = []
            },
            menu("menu.empty", ends: ["No keys yet", "Set up..."]) { $0.keys = [] },
            menu("menu.update.ready", ends: ["Install update 1.5.0"]) {
                $0.fleet = FleetSnapshot(release: .available, target: .init(commit: String(repeating: "a", count: 40), release: "1.5.0"),
                                         parts: [.init(id: "desk", name: "", kind: .mac, state: .needsYou, phase: .behind)], checked: true)
                $0.fleet.hasPrepared = true
            },
            Sample("menu.quit", ends: ["Quit anyway?"]) { Image(nsImage: MenuShot.question()) },
        ] + MenuBarIcon.allCases.map { icon in
            Sample("icon." + (icon == .ready ? "ready" : String(icon.rawValue.dropFirst("MenuBarIcon-".count)).lowercased())) { IconPicture(icon: icon) }
        }
    }

    private static let waiting = [
        DeskSnapshot.Waiting(id: "r1", relay: "build-vm", act: "Log in to an unknown host as root", expires: Sample.now.addingTimeInterval(44)),
        DeskSnapshot.Waiting(id: "r2", relay: "lab-vm", act: "Sign commit “Fix the pod timer drift”", expires: Sample.now.addingTimeInterval(51)),
    ]

    static func updates(_ all: [(String, FleetSnapshot)]) -> [Sample] {
        all.map { id, fleet in MenuSamples().menu(id, ends: ["Quit Agent Sign Desk"]) { $0.fleet = fleet } }
    }

    private func menu(_ id: String, ends: [String], _ change: (inout DeskSnapshot) -> Void) -> Sample {
        var desk = DeskSnapshot.sampleReady
        change(&desk)
        let rows = DeskMenu.rows(desk, now: Sample.now, locale: Locale(identifier: "en_US"), timeZone: .gmt)
        return Sample(id, ends: ends) { Image(nsImage: MenuShot.picture(rows)).padding(Theme.Space.l) }
    }
}

/// Opens a menu, draws its window, and closes it. The menu never stands on the screen.
@MainActor
enum MenuShot {
    static func picture(_ rows: [MenuRow]) -> NSImage {
        keepOffScreen
        let menu = NSMenu(), drawer = MenuDrawer { _ in }
        drawer.draw(rows, in: menu)
        var picture = NSImage(size: menu.size), ticks = 0
        let timer = Timer(timeInterval: 0.02, repeats: true) { t in
            MainActor.assumeIsolated {
                ticks += 1
                // It fades in.
                guard ticks > 15 else { return }
                t.invalidate()
                if let view = NSApp.windows.first(where: { $0.isVisible && isMenu($0) })?.contentView { picture = draw(view) }
                menu.cancelTrackingWithoutAnimation()
            }
        }
        // `popUp` returns when the menu closes. Until then only this mode runs.
        RunLoop.main.add(timer, forMode: .common)
        withExtendedLifetime(drawer) { _ = menu.popUp(positioning: nil, at: .zero, in: nil) }
        return picture
    }

    /// The real question, with the icon of the app.
    static func question() -> NSImage {
        let alert = DeskQuit.alert(), window = alert.window
        alert.icon = NSImage(contentsOf: IconPicture.folder.appendingPathComponent("AgentSign.icns"))
        alert.layout()
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        // Without the frame: its glass has no dark look in a picture.
        guard let view = window.contentView else { return NSImage() }
        view.layoutSubtreeIfNeeded()
        return draw(view)
    }

    private static func draw(_ view: NSView) -> NSImage {
        let image = NSImage(size: view.bounds.size)
        if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: rep)
            image.addRepresentation(rep)
        }
        return image
    }

    private static func isMenu(_ w: NSWindow) -> Bool { w.className == "NSPopupMenuWindow" }

    /// Every way to the screen goes through this method.
    private static let keepOffScreen: Void = {
        guard let menu = NSClassFromString("NSPopupMenuWindow") else { return }
        let name = #selector(NSWindow.order(_:relativeTo:))
        guard let method = class_getInstanceMethod(menu, name) else { return }
        typealias Order = @convention(c) (NSWindow, Selector, Int, Int) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Order.self)
        let moved: @convention(block) (NSWindow, Int, Int) -> Void = { w, place, other in
            w.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            original(w, name, place, other)
        }
        // On the class of the menu only, also when it inherits the method.
        class_replaceMethod(menu, name, imp_implementationWithBlock(moved), method_getTypeEncoding(method))
    }()
}

/// The icon at its real size on a light and a dark menu bar, then five times larger.
private struct IconPicture: View {
    let icon: MenuBarIcon

    var body: some View {
        VStack(spacing: Theme.Space.s) {
            bar(.light)
            bar(.dark)
            picture(scale: 5).padding(Theme.Space.l)
        }
        .padding(Theme.Space.l)
    }

    private func bar(_ look: ColorScheme) -> some View {
        picture(scale: 1)
            .frame(width: 200, height: 24)
            .background(look == .dark ? Color.black : Color.white)
            .environment(\.colorScheme, look)
    }

    @ViewBuilder private func picture(scale: CGFloat) -> some View {
        if let image = MenuBarController.icon(icon, dir: Self.folder) {
            Image(nsImage: image).resizable().frame(width: image.size.width * scale, height: image.size.height * scale).foregroundStyle(.primary)
        }
    }

    /// The files in the source: a debug build is not in the app.
    static let folder = (0..<5).reduce(URL(fileURLWithPath: #filePath)) { u, _ in u.deletingLastPathComponent() }.appendingPathComponent("desk")
}
#endif
