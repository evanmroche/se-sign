import CryptoKit
import Foundation
import LocalAuthentication

/// The faces or fingers that are set up on this device now. A key with a biometry rule stops working
/// for good when they change.
public enum Biometry {
    /// For tests.
    static var read: () -> String? = { state(of: LAContext()) }

    /// Names the set without telling it. Nil: not known, for example while Touch ID is locked.
    public static var state: String? { read() }

    static func state(of context: LAContext) -> String? {
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil), let d = context.evaluatedPolicyDomainState else { return nil }
        return Data(SHA256.hash(data: d)).base64URL
    }

    /// Something unknown is not a change.
    public static func changed(_ kept: String?, now: String?) -> Bool {
        guard let kept, let now else { return false }
        return kept != now
    }

    /// Why iOS makes no key with Face ID now. Nil: another reason, which the creation then gives.
    public static func obstacle(_ e: LAError.Code?, _ w: DeviceWords = .iPhone) -> Words? {
        switch e {
        case .passcodeNotSet?: return Words(.notice, "Set a passcode on this iPhone first.", "In Settings, open \(w.bio) & Passcode.")
        case .biometryNotEnrolled?: return Words(.notice, "Set up \(w.bio) first.", "In Settings, open \(w.bio) & Passcode.")
        default: return nil
        }
    }
}
