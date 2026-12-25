import LocalAuthentication

/// The question of the demo: is somebody there? It gives a yes or a no, and nothing that can sign.
@MainActor
protocol DemoAsking {
    /// False: this device has no Face ID set up. The demo then goes on without it.
    var isUsable: Bool { get }
    /// False: the owner wants to look at the card again.
    func ask() async -> Bool
    nonisolated func stop()
}

/// Face ID with a context of its own, for one try. No other code gets the context.
final class DemoPrompt: DemoAsking {
    static let reason = "Demo only. Nothing is signed."

    private nonisolated let context = LAContext()

    init() {
        context.touchIDAuthenticationAllowableReuseDuration = 0
        // The demo never asks for the passcode.
        context.localizedFallbackTitle = ""
    }

    var isUsable: Bool { context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) }

    func ask() async -> Bool {
        defer { stop() }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: Self.reason)
        } catch {
            switch (error as? LAError)?.code {
            case .biometryNotAvailable?, .biometryNotEnrolled?, .biometryLockout?, .passcodeNotSet?: return true
            default: return false
            }
        }
    }

    nonisolated func stop() { context.invalidate() }
}
