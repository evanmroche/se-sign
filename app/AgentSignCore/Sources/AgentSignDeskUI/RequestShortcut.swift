#if os(macOS)
import AppKit
import Carbon.HIToolbox
import Combine

/// Control-Option-Command-S in every app: it shows the request that waits. It hears only this one
/// combination, so it needs no permission. The setting is off at first.
@MainActor
public final class RequestShortcut: NSObject, ObservableObject {
    /// Starts to listen. nil: it could not. Else how to stop.
    typealias Listen = @MainActor (_ pressed: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)?

    /// The setting is on, and another app has the shortcut.
    @Published private(set) var taken = false
    private let defaults: UserDefaults
    private let listen: Listen
    private let pressed: @MainActor () -> Void
    private var stop: (@MainActor () -> Void)?

    init(defaults: UserDefaults, listen: @escaping Listen, pressed: @escaping @MainActor () -> Void) {
        (self.defaults, self.listen, self.pressed) = (defaults, listen, pressed)
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged(_:)),
                                               name: UserDefaults.didChangeNotification, object: nil)
        apply()
    }

    public convenience init(pressed: @escaping @MainActor () -> Void) {
        self.init(defaults: .standard, listen: HotKey.listen, pressed: pressed)
    }

    @objc nonisolated private func defaultsChanged(_ n: Notification) {
        // UserDefaults posts this on the thread that made the change.
        Task { @MainActor [weak self] in self?.apply() }
    }

    /// Follows the setting. When the shortcut was taken, it tries again.
    func apply() {
        let wanted = defaults.bool(forKey: DeskSettings.shortcutKey)
        if wanted, stop == nil {
            stop = listen(pressed)
        } else if !wanted, let stop {
            stop()
            self.stop = nil
        }
        let now = wanted && stop == nil
        if now != taken { taken = now }
    }
}

/// The one shortcut of this process, through Carbon. There is no newer way without a permission.
@MainActor
private enum HotKey {
    private static var pressed: (@MainActor () -> Void)?
    private static var handler: EventHandlerRef?

    static func listen(_ pressed: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)? {
        if handler == nil {
            var kind = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let call: EventHandlerUPP = { _, _, _ in
                // Carbon calls it on the main thread.
                MainActor.assumeIsolated { HotKey.pressed?() }
                return noErr
            }
            guard InstallEventHandler(GetApplicationEventTarget(), call, 1, &kind, nil, &handler) == noErr else { return nil }
        }
        var key: EventHotKeyRef?
        // Exclusive: without it, two apps can have the shortcut, and nothing says so.
        guard RegisterEventHotKey(UInt32(kVK_ANSI_S), UInt32(controlKey | optionKey | cmdKey), EventHotKeyID(signature: 0x4153_444B, id: 1),
                                  GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &key) == noErr, let key else { return nil }
        self.pressed = pressed
        return {
            UnregisterEventHotKey(key)
            self.pressed = nil
        }
    }
}
#endif
