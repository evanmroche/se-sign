import Combine
import Foundation

/// The relays of the iPhone app: the open requests, the push address and the key list of each one. It
/// keeps the three kinds of calls and their errors apart, so a slow relay or a failed push address
/// never hides a request, and a good poll never hides another error.
@MainActor
public final class PhoneEngine: ObservableObject {
    /// Everything outside of the engine, so that a test needs no keychain and no real relay.
    public struct Services {
        public var client: @Sendable (Relay) -> RelayClient
        /// The authorized_keys line of each signing key, by name.
        public var keyLines: () -> [String: String]
        public var checkContext: () -> CheckContext
        public var app: @Sendable () -> AppBuild?
        /// The bundle ID of the app.
        public var topic: String
        /// This iPhone's name for the relays, when the owner typed none.
        public var deviceName: String
        public var now: @Sendable () -> Date
        /// How long a relay may take to give its list, and to remove this iPhone.
        public var listLimit: TimeInterval = 5
        public var removeLimit: TimeInterval = 8

        public init(client: @escaping @Sendable (Relay) -> RelayClient = { RelayClient(relay: $0) },
                    keyLines: @escaping () -> [String: String] = Keys.lines, checkContext: @escaping () -> CheckContext = { Store.checkContext() },
                    app: @escaping @Sendable () -> AppBuild?, topic: String, deviceName: String,
                    now: @escaping @Sendable () -> Date = { Date() }) {
            self.client = client
            self.keyLines = keyLines
            self.checkContext = checkContext
            self.app = app
            self.topic = topic
            self.deviceName = deviceName
            self.now = now
        }
    }

    /// Key lists that failed, and the push state, are tried again after this long.
    static let every: TimeInterval = 60

    @Published public private(set) var relays: [Relay] = Store.relays
    @Published public private(set) var waiting = WaitingList()
    /// The relays that answered or failed since the app started.
    @Published public private(set) var checked: Set<String> = []
    /// Why each kind of call failed last, by rk. No entry: the last call worked, or there was none.
    @Published public private(set) var pollFaults: [String: RelayFault] = [:]
    @Published public private(set) var pushFaults: [String: RelayFault] = [:]
    @Published public private(set) var keyFaults: [String: RelayFault] = [:]
    @Published public private(set) var statuses: [String: (status: RelayStatus, at: Date)] = [:]
    /// The relays that are being removed. Nothing else asks them.
    @Published public private(set) var removing: Set<String> = []

    private let services: Services
    private var lastKeyTry = Date.distantPast
    private var lastPushTry = Date.distantPast
    private var lastAnswers: [String: Date] = [:]
    /// The relays whose push address the owner sends by hand.
    private let forced = Forced()

    /// The key list as it was read last. A new one for each picture of the screen costs too much.
    private var lastLines: [String: String] = [:]

    private var polls: RelayLane<[SignRequest]>!
    private var keyLists: RelayLane<[String: String]>!
    private var pushes: RelayLane<Void>!

    /// Read and changed from the calls, which do not run on the main thread.
    private final class Forced: @unchecked Sendable {
        private let lock = NSLock()
        private var rks: Set<String> = []
        func add(_ rk: String) { lock.withLock { _ = rks.insert(rk) } }
        func take(_ rk: String) -> Bool { lock.withLock { rks.remove(rk) != nil } }
    }

    public init(_ services: Services) {
        self.services = services
        let client = services.client, limit = services.listLimit
        let paired: (String) -> Relay? = { [weak self] rk in self?.removing.contains(rk) == false ? Store.relay(rk: rk) : nil }
        polls = RelayLane(limit: limit, paired: paired, ask: { try await client($0).pending(within: limit) },
                          took: { [weak self] in self?.tookPoll($0, $1) })
        keyLists = RelayLane(paired: paired, ask: { [weak self] r in
            let lines = await self?.services.keyLines() ?? [:]
            guard !lines.isEmpty else { throw RelayError("This iPhone has no signing key.") }
            try await client(r).updateKeys(lines)
            return lines
        }, took: { [weak self] in self?.tookKeys($0, $1) })
        pushes = RelayLane(paired: paired, ask: { [weak self, forced] r in
            let c = client(r), status = try await c.status()
            await self?.took(status, from: r)
            try await c.syncPush(status.push, app: services.app(), topic: services.topic, force: forced.take(r.rk), now: services.now())
        }, took: { [weak self] in self?.tookPush($0, $1) })
    }

    private var rks: [String] { Store.relays.map(\.rk) }

    /// Reads what is stored again.
    public func reload() {
        let now = Store.relays
        if now != relays { relays = now }
    }

    // MARK: Asking

    /// Asks every relay for its requests. `again`: also when a call is under way, for example after an
    /// answer. The other calls that are due start beside it.
    public func refresh(again: Bool = true) async {
        reload()
        startDue()
        await polls.run(rks, again: again)
    }

    /// The app came to the front.
    public func cameToFront() async {
        lastKeyTry = .distantPast
        lastPushTry = .distantPast
        await refresh()
    }

    private func startDue() {
        let now = services.now()
        let stale = Store.relays.filter { $0.keysStale == true }.map(\.rk)
        // A clock that went back must not stop the calls.
        if !stale.isEmpty, !(0..<Self.every).contains(now.timeIntervalSince(lastKeyTry)) {
            lastKeyTry = now
            Task { await keyLists.run(stale) }
        }
        if !(0..<Self.every).contains(now.timeIntervalSince(lastPushTry)) { Task { await syncPush(again: false) } }
    }

    private func tookPoll(_ relay: Relay, _ answer: Result<[SignRequest], Error>) {
        let now = services.now(), rk = relay.rk
        switch answer {
        case .success(let list):
            pollFaults[rk] = nil
            lastAnswers[rk] = now
            Store.noteAnswer(rk, at: now)
            if !list.isEmpty { Store.noteRequest(rk, at: now) }
            let gone = waiting.took(list, of: relay, context: services.checkContext)
            for r in gone { Task { await findEnd(of: r) } }
        case .failure(let error):
            if error is CancellationError { return }
            pollFaults[rk] = fault(error, after: pollFaults[rk], at: now)
            Store.noteFault(rk, error, answered: lastAnswers[rk], at: now)
        }
        checked.insert(rk)
    }

    private func fault(_ error: Error, after old: RelayFault?, at now: Date) -> RelayFault {
        var new = RelayFault(error, at: now)
        if let old { new.since = old.since }
        return new
    }

    /// How a request ended that is not in the list any more. This device's history knows its own
    /// answers, and those of the notification card. For the others, the relay says it once more.
    private func findEnd(of r: WaitingRequest) async {
        let own = Store.entries.lazy.compactMap { e -> HistoryEntry.Result? in
            if case .request(let q) = e.content, q.id == r.request.id, q.rk == r.relay.rk { return q.result }
            return nil
        }.first
        var result = own
        if own == nil {
            let client = services.client(r.relay), id = r.request.id, limit = services.listLimit
            let answer = try? await within(limit, relay: r.relay.name) { try await client.fetch(id, within: limit).request() }
            // The relay's list says that it is over. Only its signed answer says how.
            guard let answer, answer.id == id, let phase = RequestPhase(endOf: answer) else { return }
            result = HistoryEntry.result(phase)
        }
        guard let result, Store.relay(rk: r.relay.rk) != nil else { return }
        waiting.ended(r, result, at: services.now())
    }

    /// Takes away the rows that are over. The view calls it each second.
    public func sweep() {
        waiting.sweep(now: services.now(), silent: Set(pollFaults.keys), clockAhead: RelayClient.clockAhead)
    }

    // MARK: The key list

    /// Sends the key list to these relays, or to all. Returns the names of the relays that do not have it now.
    @discardableResult
    public func sendKeys(to rk: String? = nil) async -> [String] {
        let targets = rks.filter { rk == nil || $0 == rk }, now = services.now()
        // First, so that a relay still counts as behind when the app ends here.
        for t in targets {
            Store.setKeysStale(true, rk: t)
            Store.noteMissing(\.keysMissing, true, rk: t, at: now)
        }
        lastLines = services.keyLines()
        reload()
        lastKeyTry = now
        await keyLists.run(targets, again: true)
        return Store.relays.filter { targets.contains($0.rk) && $0.keysStale == true }.map(\.name)
    }

    private func tookKeys(_ relay: Relay, _ answer: Result<[String: String], Error>) {
        let now = services.now(), rk = relay.rk
        switch answer {
        case .success(let sent):
            keyFaults[rk] = nil
            Store.noteSentKeys(rk, sent)
            // Another change can have come during the call. The next try then sends it.
            lastLines = services.keyLines()
            let isNow = lastLines == sent
            Store.setKeysStale(!isNow, rk: rk)
            Store.noteMissing(\.keysMissing, !isNow, rk: rk, at: now)
            if !isNow { lastKeyTry = .distantPast }
        case .failure(let error):
            if error is CancellationError { return }
            keyFaults[rk] = fault(error, after: keyFaults[rk], at: now)
            Store.noteMissing(\.keysMissing, true, rk: rk, at: now)
        }
        reload()
    }

    // MARK: Banners

    /// Brings the push address on every relay up to date: after iOS gave a new one, after the app knows
    /// more about its build, and once a minute.
    public func syncPush(again: Bool = true) async {
        lastPushTry = services.now()
        await pushes.run(rks, again: again)
    }

    /// The owner's answer for one relay.
    public func setBanners(_ on: Bool, rk: String) async {
        guard Store.relay(rk: rk) != nil else { return }
        objectWillChange.send()
        Store.setBanners(on, rk)
        await pushes.run([rk], again: true)
    }

    /// `Send now`: also when it was sent a moment ago.
    public func sendAddress(rk: String) async {
        forced.add(rk)
        await pushes.run([rk], again: true)
    }

    public func banners(_ rk: String) -> BannerState {
        let s = statuses[rk]
        return .of(choice: Store.banners(rk), status: s?.status, at: s?.at, sent: Store.pushSent(rk), token: Store.apnsToken,
                   env: Store.apnsEnv, topic: services.topic)
    }

    /// What a relay can do about banners, from its own last answer. Nil: it never gave one.
    public func offer(_ rk: String) -> BannerOffer? { statuses[rk].map { .of($0.status.push, topic: services.topic) } }

    private func took(_ status: RelayStatus, from relay: Relay) {
        guard Store.relay(rk: relay.rk) != nil else { return }
        statuses[relay.rk] = (status, services.now())
    }

    private func tookPush(_ relay: Relay, _ answer: Result<Void, Error>) {
        let now = services.now(), rk = relay.rk
        switch answer {
        case .success: pushFaults[rk] = nil
        case .failure(let error):
            if error is CancellationError { return }
            pushFaults[rk] = fault(error, after: pushFaults[rk], at: now)
        }
        Store.noteMissing(\.addressMissing, banners(rk) == .noAddress, rk: rk, at: now)
    }

    // MARK: What the screens show

    public func snapshot(keys: PhoneKeys, keyReading: HomeSnapshot.KeyReading = .done, words: DeviceWords = .iPhone, notices: NoticeSettings?, app: AppLife, time: TimeWords = TimeWords()) -> HomeSnapshot {
        let records = Store.relayRecords, lines = keys.signing.isEmpty ? [:] : lastLines, entries = Store.entries
        // A request that only the notification card saw is in the history, and one from an older version too.
        let asked = Set(entries.compactMap(\.request?.rk))
        let states = relays.map { r in
            let rk = r.rk, record = records[rk]
            return RelayState(relay: r, isChecked: checked.contains(rk), fault: pollFaults[rk], lastAnswer: lastAnswers[rk] ?? record?.lastAnswer,
                              banners: banners(rk), addressMissing: record?.addressMissing, keysMissing: record?.keysMissing,
                              keyFault: keyFaults[rk], unsentKeys: r.keysStale == true ? record?.unsentKeys(lines) : nil, status: statuses[rk]?.status,
                              hasAsked: record?.firstRequest != nil || asked.contains(rk))
        }
        let given = entries.filter { if case .request(let q) = $0.content { return q.kind == .access && q.result == .approved } else { return false } }
        return HomeSnapshot(deviceName: Store.deviceName ?? services.deviceName, words: words, keys: keys, keyReading: keyReading, relays: states, waiting: waiting.items,
                            clockAhead: Dictionary(uniqueKeysWithValues: relays.compactMap { r in RelayClient.clockAhead(r.rk).map { (r.rk, $0) } }),
                            access: Store.openAccess(now: time.now), accessGiven: given.count, notices: notices, app: app,
                            trustedHosts: Set(Store.hosts.names.values).count, historyEntries: entries.count, setupState: Store.setup ?? SetupState(), keysToInstall: Store.keysToInstall, time: time)
    }

    // MARK: Pairing

    /// Pairs with the relay of a link. Returns what it can do about banners. Throws a `PairError`.
    ///
    /// The pairing sends no push address. The relay gets one only after the owner says yes to banners.
    @discardableResult
    public func pair(_ link: PairingLink, transport: Data?) async throws -> (relay: Relay, offer: BannerOffer) {
        var relay = link.relay
        let keys = services.keyLines(), device = Store.deviceName ?? services.deviceName
        relay.device = device
        guard !keys.isEmpty, let transport else { throw PairError(.noKeys, "The keys are missing. Make them first.") }
        // Two relays with one name would get the same certificate principal.
        if let other = Store.relays.first(where: { $0.name == relay.name && $0.rk != relay.rk }) {
            throw PairError(.nameTaken(relay: other.name, rk: other.rk), "You already paired another relay named \(other.name). Remove that one first if this one replaces it.")
        }
        let res: RelayClient.PairResult
        do {
            res = try await services.client(relay).pair(code: link.code, device: device, apnsToken: "", apnsEnv: Store.apnsEnv,
                                                        keys: keys, transportKey: transport)
        } catch {
            throw PairError(PairTrouble(error, relay: relay.name), "\(error)")
        }
        // The relay must say the same rk that the link's key gives.
        guard res.rk == relay.rk else { throw PairError(.wrongRelay, "The relay answered with another identity (\(res.rk)).") }
        forget(relay.rk)
        Store.save(relay)
        // An address that iOS gave during the call was sent to nobody, so nothing here may say that it was.
        RelayClient.forgetPush(relay.rk)
        Store.noteSentKeys(relay.rk, keys)
        // A key change during the call went to the other relays only.
        let isNow = services.keyLines() == keys
        Store.setKeysStale(!isNow, rk: relay.rk)
        Store.noteMissing(\.keysMissing, !isNow, rk: relay.rk, at: services.now())
        Store.log(.paired, relay.name)
        for restart in [polls.restart, keyLists.restart, pushes.restart] { restart(relay.rk) }
        reload()
        // The owner does not wait for the other relays.
        Task { await syncPush() }
        Task { await refresh() }
        return (relay, .of(res.push, topic: services.topic))
    }

    // MARK: Removing

    public enum Removal: Equatable, Sendable {
        case removed
        /// The relay did it, but could not save it yet.
        case notSaved
        /// It did not answer, so it still has this iPhone on its list.
        case finishOnServer(command: String)
    }

    /// Asks the relay to remove this iPhone, then removes the relay here, whatever it answered.
    public func remove(_ relay: Relay) async -> Removal {
        let rk = relay.rk
        guard Store.relay(rk: rk) != nil, removing.insert(rk).inserted else { return .removed }
        let client = services.client(relay)
        var out = Removal.removed
        do {
            try await within(services.removeLimit, relay: relay.name) { try await client.removeDevice() }
        } catch {
            switch (error as? RelayError).map({ RelayTrouble($0, relay: relay.name) }) {
            // It does not know this iPhone, so there is nothing to remove.
            case .unpaired?: break
            case .removedNotSaved?: out = .notSaved
            default: out = .finishOnServer(command: DeviceName.unpairCommand(relay.device ?? services.deviceName))
            }
        }
        Store.forget(relay)
        // Also the notification key.
        RelayClient.forgetPush(rk)
        Store.log(.removedRelay, relay.name)
        forget(rk)
        removing.remove(rk)
        reload()
        return out
    }

    /// Removes this iPhone from all relays at the same time.
    public func removeAll() async -> [(relay: Relay, result: Removal)] {
        let tasks = Store.relays.map { r in (r, Task { await remove(r) }) }
        var out: [(relay: Relay, result: Removal)] = []
        for (r, t) in tasks { out.append((r, await t.value)) }
        return out
    }

    private func forget(_ rk: String) {
        waiting.forget(rk)
        checked.remove(rk)
        lastAnswers[rk] = nil
        statuses[rk] = nil
        pollFaults[rk] = nil
        pushFaults[rk] = nil
        keyFaults[rk] = nil
    }
}
