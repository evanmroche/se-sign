#if os(macOS) && DEBUG
import AgentSignCore
import AppKit
import SwiftUI

/// Shows a sample in a real window, and draws that window to a picture without the screen. A text field,
/// a list, and a scroll view are in it, which `ImageRenderer` leaves out. Shadow and glass are not.
@MainActor
final class WindowShot {
    let sample: Sample
    let window: NSWindow
    private let defaults: UserDefaults
    static let scale: CGFloat = 2
    /// Another size for the main window (`--size`).
    static var size: NSSize?
    /// Of this process: two runs at the same time must not change each other's switches.
    private static let suite = "agent-sign-desk-gallery-\(getpid())"

    init(_ sample: Sample, dark: Bool, contrast: Bool) {
        self.sample = sample
        // The switches of a sample must not reach the owner's settings, or the next sample.
        let own = UserDefaults(suiteName: Self.suite)!
        own.removePersistentDomain(forName: Self.suite)
        defaults = own
        Theme.moreContrast = contrast
        // A sheet takes its look from the app, not from the window.
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let view = sample.screen(defaults: own).environment(\.controlActiveState, .key)
        switch sample.place {
        case .panel:
            window = DeskNSPanel(card: NSHostingView(rootView: view))
        case .fit, .window:
            let host = NSHostingController(rootView: view)
            var style: NSWindow.StyleMask = [.borderless]
            if case .window = sample.place { style = [.titled, .closable, .miniaturizable, .resizable] }
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: style, backing: .buffered, defer: false)
            window.title = "Agent Sign Desk"
            if case .window(let width, let height) = sample.place {
                host.sizingOptions = []
                // The main window. The settings and the self-tests are narrower, and have a plain title bar.
                if width >= Theme.Desk.smallest.width {
                    window.styleMask = DeskWindowController.style
                    DeskWindowController.dress(window)
                }
                window.contentViewController = host
                window.setContentSize(width >= Theme.Desk.smallest.width ? Self.size ?? NSSize(width: width, height: height) : NSSize(width: width, height: height))
            } else {
                window.contentViewController = host
                window.setContentSize(host.view.fittingSize)
            }
        }
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
    }

    func close() {
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
        window.orderOut(nil)
        window.contentViewController = nil
        window.contentView = nil
        defaults.removePersistentDomain(forName: Self.suite)
    }

    /// Draws until two pictures are the same. The note says when that did not happen.
    func picture() async -> (picture: NSBitmapImageRep, note: String?) {
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFrontRegardless()
        var last: NSBitmapImageRep?
        for _ in 0..<25 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            let now = draw()
            if let last, same(last, now) { return (now, nil) }
            last = now
        }
        return (last!, "the picture still changes")
    }

    private func same(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Bool {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh, let p = a.bitmapData, let q = b.bitmapData else { return false }
        return memcmp(p, q, a.bytesPerRow * a.pixelsHigh) == 0
    }

    /// The window, and on it its sheet, with 2 pixels for each point.
    private func draw() -> NSBitmapImageRep {
        var parts = [window]
        while let sheet = parts.last?.attachedSheet { parts.append(sheet) }
        // The clear panel needs something behind it, to show its corners.
        let margin: CGFloat = { if case .panel = sample.place { return 24 } else { return 0 } }()
        let all = parts.map(\.frame).reduce(window.frame) { $0.union($1) }.insetBy(dx: -margin, dy: -margin)
        let rep = bitmap(all.size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
            (margin > 0 ? NSColor.underPageBackgroundColor : NSColor.windowBackgroundColor).setFill()
            NSRect(origin: .zero, size: all.size).fill()
        }
        for w in parts {
            // The parent of the content is the frame, with the title bar.
            guard let view = w.contentView?.superview ?? w.contentView else { continue }
            view.layoutSubtreeIfNeeded()
            let own = bitmap(view.bounds.size)
            view.cacheDisplay(in: view.bounds, to: own)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            if w !== window {
                // The window server gives a sheet its round corners and its edge. A picture has neither.
                let frame = w.frame.offsetBy(dx: -all.minX, dy: -all.minY), edge = NSBezierPath(roundedRect: frame, xRadius: 26, yRadius: 26)
                edge.lineWidth = 1.5
                NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
                    NSColor.tertiaryLabelColor.setStroke()
                    edge.stroke()
                }
                edge.addClip()
            }
            own.draw(in: w.frame.offsetBy(dx: -all.minX, dy: -all.minY), from: .zero, operation: .sourceOver, fraction: 1,
                     respectFlipped: false, hints: nil)
            drawSidebar(of: view, at: NSPoint(x: w.frame.minX - all.minX, y: w.frame.minY - all.minY))
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// From macOS 26 on, a sidebar lies on glass, and a picture of the window has a white or black area
    /// there. This draws a plain surface in its place, and the list on it.
    private func drawSidebar(of frame: NSView, at origin: NSPoint) {
        func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
        func paint(_ v: NSView) {
            let own = bitmap(v.bounds.size)
            v.cacheDisplay(in: v.bounds, to: own)
            own.draw(in: v.convert(v.bounds, to: nil).offsetBy(dx: origin.x, dy: origin.y), from: .zero, operation: .sourceOver, fraction: 1,
                     respectFlipped: false, hints: nil)
        }
        for glass in all(frame) where glass.className.hasSuffix("GlassEffectView") {
            guard let side = glass.superview, let list = all(glass).first(where: { $0 is NSTableView }) else { continue }
            NSApp.effectiveAppearance.performAsCurrentDrawingAppearance {
                NSColor.windowBackgroundColor.setFill()
                side.convert(side.bounds, to: nil).offsetBy(dx: origin.x, dy: origin.y).fill()
                NSColor.quaternarySystemFill.setFill()
                NSBezierPath(roundedRect: glass.convert(glass.bounds, to: nil).offsetBy(dx: origin.x, dy: origin.y), xRadius: 18, yRadius: 18).fill()
            }
            paint(list)
            // The three buttons stand on the glass.
            if let bar = glass.window?.standardWindowButton(.closeButton)?.superview { paint(bar) }
        }
    }

    /// The scale is fixed: the screen of the machine must not change the picture.
    private func bitmap(_ size: NSSize) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * Self.scale), pixelsHigh: Int(size.height * Self.scale), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        return rep
    }

    /// The buttons that a check looks for, by accessibility identifier, and the texts that end with an
    /// ellipsis on purpose.
    func elements() -> (buttons: [String: [SampleState.Button]], ellipses: [String], spoken: [String], nameless: [String]) {
        var buttons: [String: [SampleState.Button]] = [:], ellipses: [String] = [], spoken: [String] = [], nameless: [String] = []
        // The elements of SwiftUI answer these names, but they do not have the protocol NSAccessibility.
        func ask(_ e: NSObject, _ name: String, _ getter: String? = nil) -> Any? {
            e.responds(to: Selector((getter ?? name))) ? e.value(forKey: name) : nil
        }
        func walk(_ e: NSObject, _ depth: Int) {
            guard depth < 60 else { return }
            if let id = ask(e, "accessibilityIdentifier") as? String, id == SampleState.approveID || id == SampleState.denyID {
                buttons[id, default: []].append(.init(frame: (ask(e, "accessibilityFrame") as? NSValue)?.rectValue ?? .zero,
                                                      enabled: ask(e, "accessibilityEnabled", "isAccessibilityEnabled") as? Bool ?? false))
            }
            ellipses += ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { ask(e, $0) as? String }
                .filter { $0.hasSuffix("…") || $0.hasSuffix("...") }
            if let role = ask(e, "accessibilityRole") as? String, !["AXScrollArea", "AXScrollBar", "AXValueIndicator", "AXSplitter"].contains(role) {
                let f = (ask(e, "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
                let texts = [("title", "accessibilityTitle"), ("label", "accessibilityLabel"), ("value", "accessibilityValue"), ("help", "accessibilityHelp")]
                    .compactMap { n, key in ask(e, key).map { "\($0)" }.flatMap { $0.isEmpty ? nil : " \(n)=\"\($0)\"" } }.joined()
                let off = ask(e, "accessibilityEnabled", "isAccessibilityEnabled") as? Bool == false ? " dimmed" : ""
                // A group with no words only holds others.
                let isControl = ["AXButton", "AXCheckBox", "AXTextField", "AXPopUpButton", "AXLink"].contains(role)
                // The arrows of a scroll bar have no name. They are off.
                if isControl, off.isEmpty, !texts.contains("title="), !texts.contains("label=") { nameless.append("a control has no name for VoiceOver: \(role) at \(f)") }
                if !texts.isEmpty || !["AXGroup", "AXHostingView", "AXUnknown"].contains(role) { spoken.append("[\(role.dropFirst(2))\(off)]\(texts) \(Int(f.width.rounded()))x\(Int(f.height.rounded()))") }
            }
            for child in ask(e, "accessibilityChildren") as? [NSObject] ?? [] { walk(child, depth + 1) }
        }
        for w in [window, window.attachedSheet] { if let v = w?.contentView { walk(v, 0) } }
        return (buttons, ellipses, spoken, nameless)
    }

    /// Changes every window of this process, also the sheets that SwiftUI makes: a window may be larger than
    /// the screen, it has the scale of the picture and not of the screen, and it draws its controls as the
    /// front window does. It also turns on the accessibility elements, which SwiftUI makes only for a reader.
    static func prepareProcess() {
        func set(_ name: String, _ block: Any) {
            guard let m = class_getInstanceMethod(NSWindow.self, Selector((name))) else { return }
            method_setImplementation(m, imp_implementationWithBlock(block))
        }
        let yes: @convention(block) (NSWindow) -> Bool = { _ in true }
        for name in ["hasKeyAppearance", "hasMainAppearance", "_hasActiveAppearance", "_hasActiveControls"] { set(name, yes) }
        let double: @convention(block) (NSWindow) -> CGFloat = { _ in scale }
        set("backingScaleFactor", double)
        let anySize: @convention(block) (NSWindow, NSRect, NSScreen?) -> NSRect = { _, frame, _ in frame }
        set("constrainFrameRect:toScreen:", anySize)
        // By its name, because Swift marks the setter as old. There is no new one for this attribute.
        let setter = "accessibilitySetValue:forAttribute:"
        _ = NSApp.perform(Selector(setter), with: true, with: "AXEnhancedUserInterface")
    }
}
#endif
