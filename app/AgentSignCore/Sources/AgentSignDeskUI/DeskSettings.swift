import AgentSignCore
import Foundation

/// The UserDefaults keys of the desk. The window, the menu, and the updater read them from here.
public enum DeskSettings {
    #if os(macOS)
    /// "Show details" and "Show in menu bar". The approval card reads the first one too.
    public static let showDetailsKey = Theme.showDetailsKey
    public static let showMenuBarIconKey = Theme.showMenuBarIconKey
    #endif
    /// "Check for updates automatically". On by default. Off: the desk contacts the source only after a click.
    public static let autoCheckKey = "autoCheck"
    /// "Install updates automatically". Off by default, and off while the checks are off.
    public static let autoKey = "autoUpdate"

    public static func checks(_ d: UserDefaults = .standard) -> Bool { d.object(forKey: autoCheckKey) as? Bool ?? true }
    public static func installs(_ d: UserDefaults = .standard) -> Bool { checks(d) && d.bool(forKey: autoKey) }
    /// The checks that go off take the installs with them, so that nothing installs by surprise when they are on again.
    public static func setChecks(_ on: Bool, _ d: UserDefaults = .standard) {
        d.set(on, forKey: autoCheckKey)
        if !on { d.set(false, forKey: autoKey) }
    }
    /// "Allow deleting keys from the YubiKey". Off by default, off at each launch, off when the
    /// main window or the settings close, and off again after a delete.
    public static let allowYubiKeyDeleteKey = "allowYubiKeyDelete"
    /// "Play a sound for a request". On by default.
    public static let soundKey = "requestSound"
    /// The shortcut that gives the waiting card the keyboard. Off by default.
    public static let shortcutKey = "showRequestShortcut"

    /// The window opened by itself once, on the first start.
    public static let startedKey = "startedBefore"
    /// The overview shows the steps of the setup, until the owner ends it.
    public static let setupKey = "setup"
    /// A step of the setup that the owner skipped.
    static func setupSkipKey(_ s: SetupProgress.Step) -> String { "setupSkip.\(s.rawValue)" }
    /// The owner looked at the sample request.
    static let setupTriedKey = "setupTried"

    /// Begins the setup, also again after a skip. What is done stays done.
    public static func startSetup() {
        for s in SetupProgress.Step.allCases { UserDefaults.standard.removeObject(forKey: setupSkipKey(s)) }
        UserDefaults.standard.set(true, forKey: setupKey)
    }

    public static func turnOffYubiKeyDelete() {
        UserDefaults.standard.set(false, forKey: allowYubiKeyDeleteKey)
    }
}
