#if os(macOS) && DEBUG
import AgentSignCore
import Foundation
import SwiftUI

/// Invented data for the window and the menu. Start from `ready`, and change what the state is about.
extension DeskSnapshot {
    static let sampleEmpty = DeskSnapshot(device: "mac-mini", version: "1.4.0", polled: true,
                                          fleet: FleetSnapshot(release: .current, version: "1.4.0", summary: "Agent Sign Desk is up to date."))

    static var sampleReady: DeskSnapshot {
        var s = sampleEmpty
        s.relays = [
            RelayInfo(name: "build-vm", url: "https://build-vm.example.com", rk: "Zk3vX0aBcD1eF2gH", reachable: true),
            RelayInfo(name: "lab-vm", url: "https://lab-vm.example.com", rk: "Qm8nP4rStU5vW6xY", reachable: true, viaLocal: true),
        ]
        s.keys = [
            KeyInfo(name: "mac-login", fingerprint: "SHA256:q3Zx8kP1mNw2vR7tYb5cL0dF4gH6jK9sA1eU3iO8pQc", isEnclave: true),
            KeyInfo(name: "yk-git", fingerprint: "SHA256:b7Tn2wE5rXy9uI1oP3aS6dF8gH0jK4lZ2xC5vB7nM9q", isEnclave: false),
        ]
        s.yubiKey = YubiKeyInfo(count: 1, loaded: ["yk-git"], serial: "12345678", hasYkman: true)
        s.recent = [
            Recent(time: Sample.now.addingTimeInterval(-1500), line: "lab-vm ssh login \"deploy@web-01\": denied", outcome: .refused),
            Recent(time: Sample.now.addingTimeInterval(-240), line: "build-vm git signature \"Fix the pod timer drift\": approved", outcome: .approved),
        ]
        return s
    }
}

/// The window as it is now.
final class WindowSamples: SampleSet {
    override var samples: [Sample] {
        [
            page("desk.starting") { $0.polled = false },
            page("desk.ready") { _ in },
            page("desk.oneoffline") { $0.relays[0].reachable = false },
            page("desk.alloffline") { s in
                for i in s.relays.indices { s.relays[i].reachable = false }
            },
            Sample("desk.norelay", .window(520, 800)) { DeskWindowView(model: DeskModel(.sampleEmpty)) },
        ]
    }

    private func page(_ id: String, _ change: @escaping (inout DeskSnapshot) -> Void) -> Sample {
        var s = DeskSnapshot.sampleReady
        change(&s)
        return Sample(id, .window(520, 920), ends: ["Quit Agent Sign Desk"]) { DeskWindowView(model: DeskModel(s)) }
    }
}
#endif
