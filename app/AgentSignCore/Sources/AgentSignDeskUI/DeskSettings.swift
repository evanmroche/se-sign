import AgentSignCore
import Foundation

/// The UserDefaults keys of the desk. The window, the menu, and the updater read them from here.
public enum DeskSettings {
    #if os(macOS)
    /// "Show details" and "Show in menu bar". The approval card reads the first one too.
    public static let showDetailsKey = Theme.showDetailsKey
    public static let showMenuBarIconKey = Theme.showMenuBarIconKey
    #endif
    /// "Install updates automatically". Off by default.
    public static let autoKey = "autoUpdate"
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
