#if DEBUG && targetEnvironment(simulator)
import AgentSignCore
import SwiftUI

/// The home screen in each of its states.
final class HomeSamples: SampleSet {
    private typealias H = SampleHome

    private func home(_ id: String, _ change: @escaping (inout HomeSnapshot) -> Void) -> Sample {
        Sample(id) { NavigationStack { HomePage(home: H.home(change), hasDemo: true) } }
    }

    private func large(_ id: String, _ size: DynamicTypeSize) -> Sample {
        Sample(id) { NavigationStack { HomePage(home: H.home { $0.waiting = H.requests }) }.dynamicTypeSize(size) }
    }

    private func notice(_ id: String, _ words: Words, _ button: String? = nil) -> Sample {
        Sample(id) {
            NavigationStack { HomePage(home: H.home()) }
                .sheet(isPresented: .constant(true)) { FitSheet { NoticePage(words: words, button: button, run: {}, close: {}) } }
        }
    }

    private static func first(_ change: @escaping (inout RelayState) -> Void) -> (inout HomeSnapshot) -> Void { { change(&$0.relays[0]) } }
    private static let old = Sample.now.addingTimeInterval(-3600)

    override var samples: [Sample] {
        [
            home("home.deadkeys") { h in h.keys = H.keys { k in for i in k.signing.indices { k.signing[i].isDead = true } } },
            home("home.unsafekey") { h in h.keys = H.keys { $0.signing[0].protection?.canBeCopied = true } },
            home("home.keymissing") { $0.keys = H.keys { $0.transport = nil } },
            home("home.nokeys") { $0.keys = PhoneKeys() },
            home("home.norelay") {
                $0.relays = []
                ($0.trustedHosts, $0.historyEntries) = (0, 0)
            },
            home("home.unpaired", Self.first(H.unpaired)),
            home("home.pushoff.new") { $0.notices = NoticeSettings(.notAsked) },
            home("home.pushoff.denied") { $0.notices = NoticeSettings(.denied) },
            home("home.bannersoff") { $0.notices = NoticeSettings(.allowed, banners: false) },
            home("home.timesensitive") { $0.notices = NoticeSettings(.allowed, timeSensitive: false) },
            home("home.alloffline") { for i in $0.relays.indices { H.away(&$0.relays[i]) } },
            home("home.oneoffline") {
                H.away(&$0.relays[0])
                $0.relays[1].relay.keysStale = true
            },
            home("home.tokennotsent", Self.first { ($0.banners, $0.addressMissing) = (.noAddress, Self.old) }),
            home("home.waiting1") { $0.waiting = [H.requests[1]] },
            home("home.waiting3") {
                $0.waiting = H.requests
                ($0.access, $0.accessGiven) = ([H.access()], 1)
            },
            home("home.checking") { for i in $0.relays.indices { $0.relays[i].isChecked = false } },
            home("home.ready") { _ in },
            home("home.nobanners") { for i in $0.relays.indices { $0.relays[i].banners = i == 0 ? .off : .notPossible } },
            home("home.access") { ($0.access, $0.accessGiven) = ([H.access()], 9) },
            home("home.keysstale", Self.first { ($0.relay.keysStale, $0.keysMissing) = (true, Self.old) }),
            home("home.relays8") { h in h.relays = [H.relay()] + (1...7).map { H.relay("worker-\($0)") } },
            home("home.longnames") {
                $0.deviceName = "The iPhone of Ada Lovelace for the night shift"
                $0.relays = [H.relay("build-vm-of-the-night-shift-0001", H.away), H.relay("a")]
                $0.waiting = [H.longRequest]
                $0.access = [H.access("build-vm-of-the-night-shift-0001")]
            },
            home("home.ended") { h in
                let r = H.requests
                h.waiting = [HistoryEntry.Result.approvedOn("mac-desk"), .expired, .denied].enumerated().map { i, end in
                    var w = r[i]
                    w.end = .init(end, at: Sample.now)
                    return w
                }
            },
            large("home.ax3.waiting", .accessibility3), large("home.ax5.waiting", .accessibility5),
            notice("home.notice.good", KeyRules.Replacement(replaced: ["login", "git", "ssh-ca"], failed: []).words),
            notice("home.notice.bad", CardText.Keys.pushDidNotStart("no valid aps-environment entitlement"), "Try again"),
            Sample("sheet.newkey") {
                NavigationStack { HomePage(home: H.home()) }.sheet(isPresented: .constant(true)) { NewKeySheet().environmentObject(AppModel()) }
            },
        ]
    }
}
#endif
