#if os(macOS) && DEBUG
import AgentSignCore
import AppKit
import SwiftUI

/// The real menu, opened outside of the screen, and the real icons.
final class MenuSamples: SampleSet {
    override var samples: [Sample] {
        [
            menu("menu.ready", submenus: true, ends: ["Quit Agent Sign Desk", "Manage keys...", "Denied, lab-vm"]) { $0.history = Self.history },
            menu("menu.waiting", ends: ["unknown host as root", "pod timer drift"]) { $0.waiting = Self.waiting },
            menu("menu.access", ends: ["can log in"]) { s in
                s.waiting = [Self.waiting[0]]
                s.relays[1].unpaired = true
                s.access = [.init(id: "a1", relay: "build-vm", until: Sample.now.addingTimeInterval(900))]
            },
            menu("menu.offline", ends: ["Not plugged in"]) { s in
                s.relays[0].reachable = false
                s.relays.append(.init(name: "mac-mini", url: "https://mac-mini.example.com", rk: "Wx7yZ1aB2cD3eF4g"))
                s.yubiKey = .init()
            },
            menu("menu.norelay", ends: ["Quit Agent Sign Desk"]) { $0.relays = [] },
            menu("menu.empty", submenus: true, ends: ["No keys", "No requests yet"]) { s in
                s.keys = []
                s.history = []
            },
            Sample("menu.quit", ends: ["Quit anyway?"]) { Image(nsImage: MenuShot.question()) },
        ] + MenuBarIcon.allCases.map { icon in
            Sample("icon." + (icon == .ready ? "ready" : String(icon.rawValue.dropFirst("MenuBarIcon-".count)).lowercased())) { IconPicture(icon: icon) }
        }
    }

    private static let waiting = [
        DeskSnapshot.Waiting(id: "r1", relay: "build-vm", act: "Log in to an unknown host as root", expires: Sample.now.addingTimeInterval(51)),
        DeskSnapshot.Waiting(id: "r2", relay: "lab-vm", act: "Sign commit “Fix the pod timer drift”", expires: Sample.now.addingTimeInterval(44)),
    ]

    private static let history: [HistoryEntry] = {
        func entry(_ minutes: Double, _ relay: String, _ act: String, _ result: HistoryEntry.Result) -> HistoryEntry {
            let end = Sample.now.addingTimeInterval(-60 * minutes)
            let review = Review(method: "mac-git", status: .approvable, kindLabel: "", icon: "", verb: "", title: "", rows: [], body: [],
                                unknownHostKey: nil, relayName: relay)
            let json = #"{"id":"r","relay":"","rk":"","state":"approved","created":0,"expires":0,"key":"mac-git","public_key":"","data":""}"#
            let request = try! JSONDecoder().decode(SignRequest.self, from: Data(json.utf8))
            let from = Relay(name: relay, url: URL(string: "https://\(relay).example.com")!, key: "")
            var e = HistoryEntry(date: end, review, request: request, relay: from, result: result, asked: end, words: .mac)
            if case .request(var r) = e.content {
                r.act = act
                e.content = .request(r)
            }
            return e
        }
        return [
            entry(4, "build-vm", "Sign commit “Fix the pod timer drift”", .approved),
            entry(25, "lab-vm", "Log in to web-01 as deploy", .denied),
            entry(47, "lab-vm", "Log in to an unknown host as root", .refused),
            entry(1500, "build-vm", "Let build-vm log in to your servers", .expired),
        ]
    }()

    private func menu(_ id: String, submenus: Bool = false, ends: [String], _ change: (inout DeskSnapshot) -> Void) -> Sample {
        var desk = DeskSnapshot.sampleReady
        desk.device = "mac-desk"
        change(&desk)
        let rows = DeskMenu.rows(desk, now: Sample.now, locale: Locale(identifier: "en_US"), timeZone: .gmt)
        let menus = [rows] + (submenus ? rows.compactMap { if case .item(let i) = $0 { return i.submenu } else { return nil } } : [])
        return Sample(id, ends: ends) {
            HStack(alignment: .top, spacing: Theme.Space.l) {
                ForEach(Array(menus.map(MenuShot.picture).enumerated()), id: \.offset) { _, picture in
                    Image(nsImage: picture)
                }
            }
            .padding(Theme.Space.l)
        }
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
        window.orderFrontRegardless()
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
