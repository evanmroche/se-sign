#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import Foundation

/// What the iPhone app knows in a sample: two relays, three keys, and nothing wrong.
public enum SampleHome {
    public static let time = TimeWords(now: Sample.now, locale: Locale(identifier: "en_US"), timeZone: .gmt)
    private typealias Entry = PhoneKeys.Entry

    public static func keys(_ change: (inout PhoneKeys) -> Void = { _ in }) -> PhoneKeys {
        var k = PhoneKeys(signing: PhoneKey.defaults.map { Entry(key: $0) }, transport: Entry(key: .transport))
        change(&k)
        return k
    }

    public static func relay(_ name: String = "build-vm", _ change: (inout RelayState) -> Void = { _ in }) -> RelayState {
        var r = SampleRequest.relay
        if name != r.name {
            r = Relay(name: name, url: URL(string: "https://\(name).example.com")!, key: Data((Array(name.utf8) + [UInt8](repeating: 0, count: 32)).prefix(32)).base64URL)
        }
        r.paired = Sample.now.addingTimeInterval(-9 * 86400)
        var s = RelayState(relay: r, lastAnswer: Sample.now.addingTimeInterval(-2))
        change(&s)
        return s
    }

    /// The way to the relay is closed since 09:12.
    public static func away(_ r: inout RelayState) {
        var e = RelayError("Cannot reach \(r.relay.name)")
        e.unreachable = true
        r.fault = RelayFault(e, at: Sample.now)
        r.lastAnswer = Sample.now.addingTimeInterval(-29 * 60)
    }

    public static func unpaired(_ r: inout RelayState) { r.fault = RelayFault(RelayError("unauthorized", status: 401), at: Sample.now) }

    public static func home(_ change: (inout HomeSnapshot) -> Void = { _ in }) -> HomeSnapshot {
        var h = HomeSnapshot(keys: keys(), relays: [relay(), relay("mac-mini")], app: AppLife(version: "1.4.0", channel: .appstore),
                             trustedHosts: 4, historyEntries: 38, time: time)
        change(&h)
        return h
    }

    // MARK: Requests

    /// A refused commit, a commit, and an unknown host, in the order of the app.
    public static var requests: [WaitingRequest] {
        WaitingList([waiting("a", SampleRequest.loginRequest(user: "root"), left: 51), waiting("b", SampleRequest.gitRequest(SampleRequest.commitText("Fix the pod timer drift")), left: 44),
         waiting("c", SampleRequest.gitRequest(SampleRequest.commitText("Fix the pod timer drift"), namespace: "file"), left: 30, relay: relay("mac-mini").relay)]).items
    }

    public static func waiting(_ id: String, _ request: SignRequest, left: Int, relay: Relay? = nil, end: HistoryEntry.Result? = nil) -> WaitingRequest {
        var r = request
        let review = SampleRequest.review(r)
        r.id = id
        r.created = Int(Sample.now.timeIntervalSince1970) - 60 + left
        r.expires = r.created + 60
        return WaitingRequest(relay: relay ?? SampleRequest.relay, request: r, review: review, end: end.map { .init($0, at: Sample.now) })
    }

    /// One with a subject of 120 characters.
    public static var longRequest: WaitingRequest {
        waiting("long", SampleRequest.gitRequest(SampleRequest.commitText("Move the timer of the pods to the shared scheduler so that a restart of one node does not reset the count of the others")),
                left: 40)
    }

    /// SSH access that this iPhone gave, for 14 more minutes.
    public static func access(_ relay: String = "build-vm") -> OpenAccess {
        OpenAccess(id: "access", relay: relay, rk: SampleRequest.relay.rk, key: "ssh-ca", until: Sample.now.addingTimeInterval(14 * 60))
    }

    public static let pairingLink = "agentsign://pair?v=1&name=build-vm&url=https://signer.example.com&key=\(SampleRequest.relay.key)&code=\(Data(repeating: 2, count: 16).base64URL)"
}
#endif
