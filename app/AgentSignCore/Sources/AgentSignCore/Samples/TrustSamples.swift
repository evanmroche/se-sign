#if DEBUG && os(macOS)
import SwiftUI

/// The sheet of the desk card that trusts a host key. It saves nothing.
final class DeskTrustSamples: SampleSet {
    override var samples: [Sample] {
        func key(knownAs: [String] = []) -> HostKeyToTrust {
            HostKeyToTrust(fingerprint: SampleRequest.fingerprint(5), relay: SampleRequest.relay.name, claimed: Claim("db-02"), knownAs: knownAs,
                           pins: [SampleRequest.fingerprint(8): "web-01"])
        }
        func sample(_ id: String, _ key: HostKeyToTrust, ended: Bool = false, typed: String? = nil, pasted: String? = nil, ends: [String]) -> Sample {
            Sample(id, .panel, ends: ends) { DeskTrustView(key: key, requestEnded: ended, typed: typed, pasted: pasted, trust: { _ in nil }, cancel: {}) }
        }
        return [
            sample("desk.sheet.trust", key(knownAs: ["db-02"]), ends: ["known_hosts has this key"]),
            sample("desk.sheet.trust.claim", key(), ends: ["can change these", "Trust this key"]),
            sample("desk.sheet.trust.near", key(), typed: "web-0l", ends: ["Check each letter"]),
            sample("desk.sheet.trust.second", key(), typed: "WEB-01", pasted: SampleRequest.fingerprint(5), ends: ["second key for it", "It is the same key"]),
            sample("desk.sheet.trust.ended", key(), ended: true, typed: "db-02", ends: ["You can still trust this key"]),
        ]
    }
}
#endif
