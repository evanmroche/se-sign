#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// One change of a screen, to record and to look at frame by frame. The view comes from the real screen code,
/// and moves as on a device. A `Sample` stands still.
@MainActor
public struct Motion {
    public let id: String
    /// The size of the window. Nil: `play` opens the windows itself.
    public let size: CGSize?
    /// The switches in UserDefaults, as in a `Sample`.
    public let settings: [String: Bool]
    /// The time that the screen needs before the change, for example until the buttons work.
    public let wait: TimeInterval
    /// How long the recording goes on after the change began.
    public let seconds: TimeInterval
    private let make: @MainActor (MotionRun) -> AnyView

    public init<V: View>(_ id: String, size: CGSize? = nil, settings: [String: Bool] = [:], wait: TimeInterval = 0.8, seconds: TimeInterval = 0.6,
                         @ViewBuilder _ make: @escaping @MainActor (MotionRun) -> V) {
        self.id = id
        self.size = size
        self.settings = settings
        self.wait = wait
        self.seconds = seconds
        self.make = { AnyView(make($0)) }
    }

    /// The view before the change, with its place and language, and with the clock of the device.
    public func screen(_ run: MotionRun, defaults: UserDefaults) -> some View {
        for (key, on) in settings { defaults.set(on, forKey: key) }
        return make(run)
            .environment(\.timeZone, .gmt)
            .environment(\.locale, Locale(identifier: "en_US"))
            .defaultAppStorage(defaults)
    }
}

/// One recording: what starts the change, and what happened when.
@MainActor
public final class MotionRun {
    /// Starts the change. The sample sets it.
    public var play: () -> Void = {}
    /// Takes away what the sample opened.
    public var end: () -> Void = {}
    /// For example the answer of the relay. In seconds since the change began.
    public private(set) var marks: [(at: TimeInterval, name: String)] = []
    private var began: TimeInterval?

    public init() {}

    /// The start, by the clock of `ProcessInfo.systemUptime`.
    public func start() -> TimeInterval {
        let now = ProcessInfo.processInfo.systemUptime
        began = now
        play()
        return now
    }

    public func mark(_ name: String) {
        guard let began else { return }
        marks.append((ProcessInfo.processInfo.systemUptime - began, name))
    }

    public func after(_ seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { MainActor.assumeIsolated { work() } }
    }

    /// Presses a control as a reader does, so its own code runs. By identifier, or by the start of its label.
    public func press(_ name: String) {
        #if os(macOS)
        let roots: [NSObject] = NSApp.windows.filter(\.isVisible).compactMap(\.contentView)
        #else
        let roots: [NSObject] = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).reversed()
        #endif
        for r in roots {
            if let e = Self.find(name, r, 0) {
                #if os(macOS)
                _ = e.perform(Selector(("accessibilityPerformPress")))
                #else
                _ = e.accessibilityActivate()
                #endif
                return
            }
        }
        mark("NO CONTROL \(name)")
    }

    private static func find(_ name: String, _ e: NSObject, _ depth: Int) -> NSObject? {
        guard depth < 80 else { return nil }
        // The elements of SwiftUI answer these names, but they do not have the protocol.
        func ask(_ key: String) -> Any? { e.responds(to: Selector((key))) ? e.value(forKey: key) : nil }
        #if os(macOS)
        let children = ask("accessibilityChildren") as? [NSObject] ?? []
        #else
        let children = e.accessibilityElements as? [NSObject] ?? (e as? UIView)?.subviews ?? []
        #endif
        for child in children { if let found = find(name, child, depth + 1) { return found } }
        return ask("accessibilityIdentifier") as? String == name || (ask("accessibilityLabel") as? String)?.hasPrefix(name) == true ? e : nil
    }
}

extension SampleRegistry {
    public static func motions(_ wanted: String, mac: Bool) -> [Motion] {
        SampleState.matching(wanted, mac: mac).compactMap { s in allMotions.first { $0.id == s.id } }
    }
}
#endif
