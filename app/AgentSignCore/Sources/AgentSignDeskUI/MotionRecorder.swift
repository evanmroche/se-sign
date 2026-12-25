#if os(macOS) && DEBUG
import AgentSignCore
import AppKit
import SwiftUI

/// Records a `Motion` from the window server, so a frame has what the screen would show. The windows are
/// beside the screen. It writes `<id>__<look>__<ms>.png`, and what happened when in `<id>__<look>__marks.txt`.
@MainActor
enum MotionRecorder {
    private struct Shot: @unchecked Sendable {
        let at: TimeInterval
        let windows: [(frame: CGRect, alpha: CGFloat, image: CGImage)]
    }

    /// Takes pictures of all windows of this process on a thread of its own.
    private final class Camera: @unchecked Sendable {
        private let lock = NSLock()
        private var shots: [Shot] = [], isOn = true

        // By its name: the SDK marks it as old. For the windows of the own process it needs no permission.
        private typealias Take = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        private static let take: Take? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage").map { unsafeBitCast($0, to: Take.self) }

        func start() {
            Thread.detachNewThread { [self] in
                while lock.withLock({ isOn }) {
                    let shot = Self.shot()
                    lock.withLock { shots.append(shot) }
                    usleep(4000)
                }
            }
        }

        func stop() -> [Shot] {
            lock.withLock {
                isOn = false
                return shots
            }
        }

        private static func shot() -> Shot {
            let at = ProcessInfo.processInfo.systemUptime
            let all = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
            let mine = all.filter { $0[kCGWindowOwnerPID as String] as? Int32 == getpid() && ($0[kCGWindowIsOnscreen as String] as? Bool == true) }
            let windows = mine.reversed().compactMap { w -> (CGRect, CGFloat, CGImage)? in
                guard let id = w[kCGWindowNumber as String] as? UInt32, let b = w[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: b),
                      let image = take?(.null, CGWindowListOption.optionIncludingWindow.rawValue, id, CGWindowImageOption([.boundsIgnoreFraming, .bestResolution]).rawValue)?.takeRetainedValue(),
                      image.width > 1 else { return nil }
                return (frame, w[kCGWindowAlpha as String] as? CGFloat ?? 1, image)
            }
            return Shot(at: at, windows: windows)
        }
    }

    static func record(_ dir: URL, _ wanted: String, _ looks: [String], less: Bool) async throws -> [String] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        Theme.lessMotion = less
        let motions = SampleRegistry.motions(wanted, mac: true)
        var bad = motions.isEmpty ? ["no motion matches '\(wanted)'"] : []
        for m in motions {
            for look in looks {
                let name = "\(m.id)\(less ? ".less" : "")__\(look)"
                let (shots, start, run) = await film(m, dark: look == "dark")
                let ms = shots.map { Int((($0.at - start) * 1000).rounded()) }
                let area = shots.flatMap { $0.windows.map(\.frame) }.reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -16, dy: -16)
                guard !area.isInfinite, !area.isNull else {
                    bad.append("\(name): no window")
                    continue
                }
                for (t, shot) in zip(ms, shots) where t >= -100 {
                    let file = dir.appendingPathComponent(String(format: "%@__%05d.png", name, t + 1000))
                    // Else each picture stays in memory until the end.
                    try autoreleasepool { try draw(shot, in: area, dark: look == "dark").representation(using: .png, properties: [:])?.write(to: file) }
                }
                let marks = run.marks.map { "\(Int($0.at * 1000)) \($0.name)" }
                bad += marks.filter { $0.contains("NO CONTROL") }.map { "\(name): \($0)" }
                try marks.joined(separator: "\n").write(to: dir.appendingPathComponent(name + "__marks.txt"), atomically: true, encoding: .utf8)
                print("\(name)  \(shots.count) frames")
            }
        }
        return bad
    }

    private static func film(_ m: Motion, dark: Bool) async -> ([Shot], TimeInterval, MotionRun) {
        let own = UserDefaults(suiteName: "agent-sign-desk-gallery-\(getpid())")!
        own.removePersistentDomain(forName: "agent-sign-desk-gallery-\(getpid())")
        NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let run = MotionRun(), host = NSHostingController(rootView: m.screen(run, defaults: own).environment(\.controlActiveState, .key))
        host.sizingOptions = []
        // With no size it is only there to make the scene.
        let size = m.size ?? CGSize(width: 1, height: 1)
        let window = NSWindow(contentRect: .zero, styleMask: m.size == nil ? [.borderless] : DeskWindowController.style, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        if m.size != nil { DeskWindowController.dress(window) }
        window.contentViewController = host
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        if m.size == nil { host.view.layoutSubtreeIfNeeded() } else { window.orderFrontRegardless() }
        await sleep(m.wait)
        let camera = Camera()
        camera.start()
        await sleep(0.15)
        let start = run.start()
        await sleep(m.seconds)
        let shots = camera.stop()
        run.end()
        window.orderOut(nil)
        window.contentViewController = nil
        own.removePersistentDomain(forName: "agent-sign-desk-gallery-\(getpid())")
        await sleep(0.2)
        return (shots, start, run)
    }

    private static func sleep(_ s: TimeInterval) async { try? await Task.sleep(nanoseconds: UInt64(s * 1e9)) }

    /// The windows at their places, on a gray ground.
    private static func draw(_ shot: Shot, in area: CGRect, dark: Bool) -> NSBitmapImageRep {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(area.width), pixelsHigh: Int(area.height), bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let c = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
        c.setFillColor(gray: dark ? 0.3 : 0.7, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
        for w in shot.windows {
            c.setAlpha(w.alpha)
            // The window server counts from the top. The size comes from the picture: the panel can move on after its
            // frame was read.
            c.draw(w.image, in: CGRect(x: w.frame.midX - CGFloat(w.image.width) / 2 - area.minX, y: area.maxY - w.frame.minY - CGFloat(w.image.height), width: CGFloat(w.image.width), height: CGFloat(w.image.height)))
        }
        return rep
    }
}
#endif
