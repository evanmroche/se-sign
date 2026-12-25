#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import SwiftUI

private typealias R = SampleRequest

/// States that only one of the two devices has.
final class DeviceCardSamples: SampleSet {
    #if os(macOS)
    override var samples: [Sample] {
        let login = { R.login() }, commit = { R.commit { $0.caller?.chain = nil } }
        func access(_ seconds: Int? = nil, _ phase: RequestPhase = .ready, left: Int = 48) -> SampleCard {
            SampleCard(R.access("yk-ca"), phase, left: left) {
                if let seconds { $0.choices.pick(seconds) }
                $0.hasKeyboard = true
                $0.signsWith = .yubiKey
            }
        }
        func waiting(_ x: RequestPhase.Waiting) -> @MainActor () -> SampleCard { { SampleCard(login(), .waitingForOwner(x), left: 34) } }
        func failed(_ why: SignTrouble) -> @MainActor () -> SampleCard { { SampleCard(login(), .signFailed(why), left: 18) } }
        return [
            .card("card.access.desk", ends: ["Return approves"]) { access() },
            .card("card.access.2min", ends: ["Approve for 2 min"]) { access(120) },
            .card("card.access.desk.8h", ends: ["I want 8 hours of access"]) { access(8 * 3600, left: 44) },
            .card("desk.card.clicked", ends: ["Esc denies"]) {
                SampleCard(R.commit(GitCardSamples.message), left: 40) {
                    $0.hasKeyboard = true
                    $0.signsWith = .yubiKey
                }
            },
            .card("card.arming.typing", ends: ["Stop typing to answer"]) { SampleCard(commit(), .notReady, left: 52) { $0.typing = true } },
            .card("phase.waiting.touchid", ends: ["34 s left"], waiting(.biometry)),
            .card("phase.waiting.password", ends: ["34 s left"], waiting(.password)),
            .card("phase.waiting.yubikey", ends: ["Cancel"], waiting(.yubiKey)),
            .card("phase.approved.2min", ends: ["can stay longer"]) { access(120, .approved) },
            .card("phase.failed.macunavailable", ends: ["open its lid"], failed(.macUnavailable)),
            .card("phase.failed.notouch", ends: ["Try again"], failed(.noTouch)),
            .card("phase.failed.agent", failed(.agentUnreachable)),
            .card("phase.failed.library", ends: ["Copy path"], failed(.noLibrary(path: "/usr/local/lib/libykcs11.dylib"))),
            .card("pin.blocked", ends: ["yk-load"]) { SampleCard(commit(), .pin(.blocked), left: 30) { $0.hasKeyboard = true } },
            .card("refused.noyubikey", ends: ["needs the key yk-git"]) { SampleCard(commit(), .noYubiKey(key: "yk-git"), left: 46) { $0.hasKeyboard = true } },
            .card("refused.revoked", ends: ["ssh refuses it too"]) {
                var v = LoginCardSamples.unknown()
                v.refuse(.revoked(file: "~/.ssh/known_hosts"))
                return SampleCard(v, .refused, left: 50) { $0.hasKeyboard = true }
            },
        ]
    }
    #else
    override var samples: [Sample] {
        [
            .card("phase.faceid.canceled") { SampleCard(R.commit(), left: 26) },
            .card("refused.unpaired", ends: ["Open Agent Sign"]) { SampleCard(nil, .notPaired) },
        ]
    }
    #endif
}
#endif
