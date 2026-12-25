#if os(macOS)
import AgentSignCore
import Combine
import Foundation

/// What the buttons of the window and the menu do. The desk fills it. Without that, as in a sample,
/// an action does nothing.
public struct DeskActions {
    /// Reads the relays, the keys, and the YubiKey again. The snapshot is new when it returns.
    public var refresh: @MainActor () -> Void = {}

    /// Asks every relay now.
    public var tryAgain: @MainActor () -> Void = {}

    // Updates.
    public var check: @MainActor () -> Void = {}
    public var updateAll: @MainActor () -> Void = {}
    /// Tries one part again, by its ID.
    public var retry: @MainActor (_ part: String) -> Void = { _ in }
    /// "Install updates automatically" and "Check for updates automatically".
    public var setAutomatic: @MainActor (Bool) -> Void = { _ in }
    public var setChecks: @MainActor (Bool) -> Void = { _ in }
    /// Restarts into a version that is in place already.
    public var restart: @MainActor () -> Void = {}
    /// Sends the built iPhone app to TestFlight.
    public var sendPhone: @MainActor () -> Void = {}
    public var showUpdateFile: @MainActor (UpdateFile) -> Void = { _ in }

    // How the iPhone gets a new version. nil: it worked. Else why not.
    /// Looks at the certificate, the profiles and Xcode again.
    public var readPhone: @MainActor () -> Void = {}
    public var setTestFlight: @MainActor (Bool) -> String? = { _ in nil }
    public var addUploadKey: @MainActor (UploadKeyForm) async -> UploadKeyForm.Problem? = { _ in nil }
    public var removeUploadKey: @MainActor () -> String? = { nil }
    /// "Send without asking". On: Touch ID comes first, and the owner has read the text.
    public var setSendsAlone: @MainActor (Bool) async -> String? = { _ in nil }
    /// Opens the page of the settings, also with the sheet for a new key.
    public var showPhoneSettings: @MainActor (_ addKey: Bool) -> Void = { _ in }

    // Keys. `keyMessage` has the end of each change too.
    public var addFromYubiKey: @MainActor (_ name: String) async -> Void = { _ in }
    /// Finds the YubiKey and checks its key, before the question. nil: `keyMessage` says why not.
    public var prepareDeleteFromYubiKey: @MainActor (_ name: String) async -> KeyAction? = { _ in nil }
    public var perform: @MainActor (KeyAction, _ typed: String, _ pin: String) async -> KeyEnd = { _, _, _ in KeyEnd(Words(.danger, "")) }
    /// `allowPassword`: the owner chose a key that the login password guards.
    public var createMacKey: @MainActor (KeyKind, _ label: String, _ allowPassword: Bool) async -> KeyEnd = { _, _, _ in KeyEnd(Words(.danger, "")) }

    /// Makes mac-login and mac-git, if they are missing. Only after a click. `macKeyTrouble`
    /// says why it could not.
    public var makeMacKeys: @MainActor (_ allowPassword: Bool) async -> Void = { _ in }

    // Relays and this Mac. The same functions as on the command line.
    /// The name is the one that the owner typed for this Mac.
    public var pair: @MainActor (PairingLink, _ device: String) async -> Result<DeskKeyManager.Paired, PairError> = { _, _ in
        .failure(PairError(.other(""), ""))
    }
    /// Asks the relay to remove this Mac, and removes the relay here whatever it answers.
    public var removeRelay: @MainActor (_ rk: String) async -> Result<DeskKeyManager.Removal, DeskKeyRules.Refusal> = { _ in
        .failure(DeskKeyRules.Refusal(""))
    }
    /// Sends the key list to one relay. nil: it has it now. Else why not.
    public var sendKeys: @MainActor (_ rk: String) async -> String? = { _ in nil }
    /// When a relay answered last. It changes with every poll, so it is not in the snapshot.
    public var lastAnswer: @MainActor (_ rk: String) -> Date? = { _ in nil }
    /// The name for the next pairings. nil: saved. Else why not. So also for the hosts below.
    public var setDeviceName: @MainActor (String) -> String? = { _ in nil }

    // Trusted hosts.
    /// `relay`: the one whose request showed the key, if any.
    public var trustHost: @MainActor (_ fingerprint: String, _ name: String, _ relay: String?) -> String? = { _, _, _ in nil }
    public var renameHost: @MainActor (_ fingerprints: [String], _ name: String) -> String? = { _, _ in nil }
    public var removeHost: @MainActor (_ fingerprints: [String]) -> String? = { _ in nil }

    /// The whole history as text.
    public var exportHistory: @MainActor () -> String = { "" }
    /// Reads the serial again. For the settings page: a poll never does it.
    public var readYubiKey: @MainActor () -> Void = {}

    /// Gives the card of the oldest waiting request the keyboard. It answers nothing.
    public var showRequest: @MainActor () -> Void = {}

    /// Opens the sheet that pairs a relay.
    public var showPairing: @MainActor () -> Void = {}
    /// Shows a card with an invented request. It signs nothing.
    public var showSample: @MainActor () -> Void = {}

    public init() {}
}

/// A file that the owner must correct.
public enum UpdateFile: Equatable { case buildSettings, delivery }

/// Holds the newest snapshot for the views, and the actions. Use it on the main thread only.
@MainActor
public final class DeskModel: ObservableObject {
    @Published public private(set) var snapshot: DeskSnapshot
    public var actions: DeskActions

    public init(_ snapshot: DeskSnapshot = DeskSnapshot(), actions: DeskActions = DeskActions()) {
        self.snapshot = snapshot
        self.actions = actions
    }

    /// Publishes only a changed value, so the window does not redraw every poll.
    public func set<T: Equatable>(_ path: WritableKeyPath<DeskSnapshot, T>, _ value: T) {
        if snapshot[keyPath: path] != value { snapshot[keyPath: path] = value }
    }
}
#endif
