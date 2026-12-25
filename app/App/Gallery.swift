#if DEBUG && targetEnvironment(simulator)
import AgentSignCore
import Network
import SwiftUI
import UIKit
import UserNotifications

/// Pictures of the samples, in the simulator only. Launch arguments:
///   -gallery <ids>           IDs or the start of IDs, with commas between them. `all`: every sample
///   -gallery-look <looks>    light, dark, or light,dark (default light)
///   -gallery-size <name>     a text size, for example accessibility3 (default large)
///   -gallery-contrast 1      the look of Increase Contrast
///   -gallery-sheets full     every sheet at full height: iOS draws a lower one at 95%, and Apple's audit then
///                            says that each text in it is cut
///   -gallery-post <url>      goes through the samples alone. It sends <name>.png and <name>.json for each
///                            one, then `done`, with the listed states that have no sample
///   -gallery-motion 1        records the changes that `-gallery` names, frame by frame (`Motion`)
///   -gallery-less 1          with Reduce Motion
///   -gallery notify          no sample: it asks for notifications. Then a push with `"sample": "commit"` and the
///                            category SIGN_REQUEST opens the real notification card (`SampleController.Kind`)
///   -gallery demo            no sample: the real app with its demo open, on a simulator with no keychain
/// Without -gallery-post, it shows the first sample. The Darwin notification `Gallery.next` shows the next one.
struct GalleryHook: ViewModifier {
    func body(content: Content) -> some View {
        // The real screen is never on, so it asks no relay and reads no key.
        if Gallery.argument("-gallery") == "demo" {
            content.task { AppModel.shared.startDemo() }
        } else if Gallery.argument("-gallery") != nil {
            Color.clear.task { await Gallery.shared.run() }
        } else {
            content
        }
    }
}

@MainActor
final class Gallery {
    static let shared = Gallery()
    static let next = "agent-sign.gallery.next"

    /// The accessibility identifier of a small element in a window of its own. Its value is the name of the
    /// picture when the sample is ready, "" while it loads, and `done` after the last one.
    static let stateID = "gallery.state"

    private var started = false
    private var window: UIWindow?
    private let state = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private var stateWindow: UIWindow?
    private var waiting: CheckedContinuation<Void, Never>?
    private let contrast = argument("-gallery-contrast") == "1"

    nonisolated static let fullSheets = argument("-gallery-sheets") == "full"

    nonisolated static func argument(_ name: String) -> String? {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: name), i + 1 < a.count else { return nil }
        return a[i + 1]
    }

    func run() async {
        guard !started, let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        started = true
        if Self.argument("-gallery") == "notify" {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            return
        }
        Sample.fixProcess()
        Self.turnOnAccessibility()
        if Self.argument("-gallery-motion") == "1" { return await record(in: scene) }
        UIView.setAnimationsEnabled(false)
        showState(in: scene)
        let wanted = Self.argument("-gallery").flatMap { $0 == "all" ? "" : $0 } ?? ""
        let looks = (Self.argument("-gallery-look") ?? "light").split(separator: ",").map(String.init)
        let post = Self.argument("-gallery-post").flatMap(URL.init)
        for (state, sample) in SampleRegistry.matching(wanted, mac: false) {
            for look in looks {
                let (name, settled) = await show(state, sample, look: look, in: scene)
                self.state.accessibilityValue = name
                if let post { await send(state, sample, name, settled: settled, to: post) } else { await nextOne() }
            }
        }
        state.accessibilityValue = "done"
        if let post {
            let missing = SampleRegistry.problems + SampleRegistry.missing(wanted, mac: false).map { "\($0): no sample" }
            await Self.post(missing.joined(separator: "\n").data(using: .utf8)!, "done", to: post)
        }
    }

    /// Each sample gets a new window, so no sheet and no field of the last one is left.
    private func show(_ state: SampleState, _ sample: Sample, look: String, in scene: UIWindowScene) async -> (String, Bool) {
        self.state.accessibilityValue = ""
        window?.isHidden = true
        window?.rootViewController = nil
        for key in [Theme.showDetailsKey] + Array(sample.settings.keys) { UserDefaults.appGroup.removeObject(forKey: key) }
        Theme.moreContrast = contrast
        let size = Self.argument("-gallery-size") ?? "large"
        let w = UIWindow(windowScene: scene)
        w.overrideUserInterfaceStyle = look == "dark" ? .dark : .light
        // Only on request: with a fixed size, the audit says that no text can grow.
        if Self.argument("-gallery-size") != nil { w.traitOverrides.preferredContentSizeCategory = Self.sizes[size] ?? .large }
        if contrast { w.traitOverrides.accessibilityContrast = .high }
        w.rootViewController = UIHostingController(rootView: sample.screen(defaults: .appGroup))
        w.makeKeyAndVisible()
        window = w
        let name = "\(state.id)__\(look)" + (size == "large" ? "" : "-\(size)") + (contrast ? "-contrast" : "")
        // Ready is when two pictures are the same: every layout, sheet, and symbol is then there.
        var last: Data?
        for _ in 0..<20 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            let now = Self.picture(w, scale: 1).pngData()
            if now == last { return (name, true) }
            last = now
        }
        return (name, false)
    }

    private static let sizes: [String: UIContentSizeCategory] = [
        "xSmall": .extraSmall, "small": .small, "medium": .medium, "large": .large, "xLarge": .extraLarge, "xxLarge": .extraExtraLarge,
        "xxxLarge": .extraExtraExtraLarge, "accessibility1": .accessibilityMedium, "accessibility2": .accessibilityLarge,
        "accessibility3": .accessibilityExtraLarge, "accessibility4": .accessibilityExtraExtraLarge, "accessibility5": .accessibilityExtraExtraExtraLarge,
    ]

    private static func picture(_ w: UIWindow, scale: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        return UIGraphicsImageRenderer(bounds: w.bounds, format: format).image { _ in w.drawHierarchy(in: w.bounds, afterScreenUpdates: true) }
    }

    private func send(_ state: SampleState, _ sample: Sample, _ name: String, settled: Bool, to url: URL) async {
        guard let window else { return }
        var report = SampleReport(id: state.id, name: name, problems: [], notes: settled ? [] : ["the picture still changes"], ends: sample.ends, ellipses: [])
        var buttons: [String: [SampleState.Button]] = [:]
        // A view under a sheet is still in the tree, but it is hidden from a reader.
        func walk(_ e: NSObject, _ depth: Int) {
            guard depth < 80, !e.accessibilityElementsHidden, (e as? UIView)?.isHidden != true else { return }
            // By its name: the elements of SwiftUI have an identifier, but not the protocol for it.
            if e.responds(to: #selector(getter: UIAccessibilityIdentification.accessibilityIdentifier)),
               let id = e.value(forKey: "accessibilityIdentifier") as? String, id == SampleState.approveID || id == SampleState.denyID {
                buttons[id, default: []].append(.init(frame: e.accessibilityFrame, enabled: !e.accessibilityTraits.contains(.notEnabled)))
            }
            if let text = e.accessibilityLabel, text.hasSuffix("…") { report.ellipses.append(text) }
            if e.isAccessibilityElement { report.spoken.append(Self.spoken(e)) }
            if e.isAccessibilityElement, e.accessibilityTraits.contains(.button), (e.accessibilityLabel ?? "").isEmpty { report.problems.append("a button has no name for VoiceOver, at \(e.accessibilityFrame)") }
            if (e as? UITextField)?.isSecureTextEntry == true { report.notes.append("iOS keeps the text of a secure field out of this picture. Use a real screenshot") }
            if let l = e as? UILabel, let text = l.text, l.bounds.width > 0,
               l.textRect(forBounds: CGRect(x: 0, y: 0, width: l.bounds.width, height: .greatestFiniteMagnitude), limitedToNumberOfLines: 0).height > l.bounds.height + 1 {
                report.problems.append("a text is cut: \(text)")
            }
            if let all = e.accessibilityElements, !all.isEmpty {
                for case let child as NSObject in all { walk(child, depth + 1) }
            } else if let v = e as? UIView {
                for child in v.subviews { walk(child, depth + 1) }
            }
        }
        walk(window, 0)
        report.problems += state.problems(buttons, screen: window.bounds, minHeight: Theme.Size.hitArea)
        await Self.post(Self.picture(window, scale: 3).pngData() ?? Data(), name + ".png", to: url)
        await Self.post(report.json, name + ".json", to: url)
    }

    private static func spoken(_ e: NSObject) -> String {
        let names: [(UIAccessibilityTraits, String)] = [(.header, "heading"), (.button, "button"), (.link, "link"), (.selected, "selected"), (.notEnabled, "dimmed"),
                                                        (.toggleButton, "switch"), (.image, "image"), (.staticText, "text"), (.updatesFrequently, "updates")]
        let traits = names.filter { e.accessibilityTraits.contains($0.0) }.map(\.1).joined(separator: " ")
        let actions = (e.accessibilityCustomActions ?? []).map(\.name).joined(separator: ", ")
        let f = e.accessibilityFrame
        return "[\(traits)] \"\(e.accessibilityLabel ?? "")\""
            + [("value", e.accessibilityValue), ("hint", e.accessibilityHint), ("actions", actions)].filter { $0.1?.isEmpty == false }.map { " \($0.0)=\"\($0.1!)\"" }.joined()
            + " \(Int(f.minX)),\(Int(f.minY)) \(Int(f.width.rounded()))x\(Int(f.height.rounded()))"
    }

    /// A plain connection: App Transport Security stays as it is in every build.
    private static func post(_ body: Data, _ path: String, to url: URL) async {
        guard let host = url.host, let port = NWEndpoint.Port(rawValue: UInt16(url.port ?? 80)) else { return }
        let c = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
        let head = "POST /\(path) HTTP/1.1\r\nHost: \(host)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            c.start(queue: .main)
            c.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in })
            // The answer comes after the file is written.
            c.receive(minimumIncompleteLength: 1, maximumLength: 1000) { _, _, _, _ in done.resume() }
        }
        c.cancel()
    }

    // MARK: Motion

    /// Takes pictures of the screen on a thread of its own, with the state that the system draws just then.
    private final class Camera: @unchecked Sendable {
        private typealias Take = @convention(c) () -> Unmanaged<UIImage>?
        private static let take: Take? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_UICreateScreenUIImage").map { unsafeBitCast($0, to: Take.self) }
        private let lock = NSLock()
        private var shots: [(TimeInterval, UIImage)] = [], isOn = true

        func start() {
            Thread.detachNewThread { [self] in
                while lock.withLock({ isOn }) {
                    let at = ProcessInfo.processInfo.systemUptime
                    if let i = Self.take?()?.takeRetainedValue() { lock.withLock { shots.append((at, i)) } }
                    usleep(4000)
                }
            }
        }

        func stop() -> [(TimeInterval, UIImage)] { lock.withLock { isOn = false; return shots } }
    }

    private func record(in scene: UIWindowScene) async {
        guard let url = Self.argument("-gallery-post").flatMap(URL.init) else { return }
        let less = Self.argument("-gallery-less") == "1"
        Theme.lessMotion = less
        let looks = (Self.argument("-gallery-look") ?? "light").split(separator: ",").map(String.init)
        for m in SampleRegistry.motions(Self.argument("-gallery").flatMap { $0 == "all" ? "" : $0 } ?? "", mac: false) {
            for look in looks {
                for key in [Theme.showDetailsKey] + Array(m.settings.keys) { UserDefaults.appGroup.removeObject(forKey: key) }
                window?.isHidden = true
                window?.rootViewController = nil
                let run = MotionRun(), w = UIWindow(windowScene: scene)
                w.overrideUserInterfaceStyle = look == "dark" ? .dark : .light
                w.rootViewController = UIHostingController(rootView: m.screen(run, defaults: .appGroup))
                w.makeKeyAndVisible()
                window = w
                try? await Task.sleep(for: .seconds(m.wait))
                let camera = Camera()
                camera.start()
                try? await Task.sleep(for: .seconds(0.15))
                let start = run.start()
                try? await Task.sleep(for: .seconds(m.seconds))
                let shots = camera.stop(), name = "\(m.id)\(less ? ".less" : "")__\(look)"
                run.end()
                for (at, image) in shots where at > start - 0.1 {
                    let size = CGSize(width: image.size.width, height: image.size.height), format = UIGraphicsImageRendererFormat()
                    format.scale = 1
                    let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
                    await Self.post(small.pngData() ?? Data(), String(format: "%@__%05d.png", name, Int(((at - start) * 1000).rounded()) + 1000), to: url)
                }
                await Self.post(Data(run.marks.map { "\(Int($0.at * 1000)) \($0.name)" }.joined(separator: "\n").utf8), name + "__marks.txt", to: url)
            }
        }
        await Self.post(Data(), "done", to: url)
    }

    // MARK: For the UI tests

    private func showState(in scene: UIWindowScene) {
        state.isAccessibilityElement = true
        state.accessibilityIdentifier = Self.stateID
        state.accessibilityLabel = "Gallery"
        state.accessibilityValue = ""
        let w = UIWindow(windowScene: scene)
        w.frame = state.frame
        w.windowLevel = .alert + 1
        w.rootViewController = UIViewController()
        w.rootViewController?.view.addSubview(state)
        w.isUserInteractionEnabled = false
        w.isHidden = false
        stateWindow = w
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil, { _, _, _, _, _ in
            DispatchQueue.main.async {
                Gallery.shared.waiting?.resume()
                Gallery.shared.waiting = nil
            }
        }, Self.next as CFString, nil, .deliverImmediately)
    }

    private func nextOne() async { await withCheckedContinuation { waiting = $0 } }

    /// SwiftUI makes its accessibility elements only when something reads them. This is what a UI test
    /// turns on.
    private static func turnOnAccessibility() {
        guard let lib = dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW) ?? dlopen((ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"] ?? "") + "/usr/lib/libAccessibility.dylib", RTLD_NOW),
              let f = dlsym(lib, "_AXSSetAutomationEnabled") else { return }
        unsafeBitCast(f, to: (@convention(c) (Int32) -> Void).self)(1)
    }
}
#endif
