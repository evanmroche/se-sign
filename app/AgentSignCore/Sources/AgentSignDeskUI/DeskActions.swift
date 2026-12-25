#if os(macOS)
import AgentSignCore
import Combine

/// What the buttons of the window and the menu do. The desk fills it. Without that, as in a sample,
/// an action does nothing.
public struct DeskActions {
    /// Reads the relays, the keys, and the YubiKey again. The snapshot is new when it returns.
    public var refresh: @MainActor () -> Void = {}

    // Updates.
    public var check: @MainActor () -> Void = {}
    public var updateAll: @MainActor () -> Void = {}
    /// Tries one part again, by its ID.
    public var retry: @MainActor (_ part: String) -> Void = { _ in }
    public var setAutomatic: @MainActor (Bool) -> Void = { _ in }
    /// Restarts into a version that is in place already.
    public var restart: @MainActor () -> Void = {}
    /// Sends the built iPhone app to TestFlight.
    public var sendPhone: @MainActor () -> Void = {}

    // Keys. The texts are for the owner.
    public var addFromYubiKey: @MainActor (_ name: String) async -> Void = { _ in }
    /// Finds the YubiKey and checks its key, before the dialog. nil: `keyMessage` says why not.
    public var prepareDeleteFromYubiKey: @MainActor (_ name: String) async -> KeyAction? = { _ in nil }
    public var perform: @MainActor (KeyAction, _ typed: String, _ pin: String) async -> String = { _, _, _ in "" }
    public var createMacKey: @MainActor (KeyKind, _ label: String) async -> String = { _, _ in "" }

    public init() {}
}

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
