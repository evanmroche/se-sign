import AgentSignCore
import Foundation

extension AppModel {
    // MARK: Requests

    /// A tap on a row.
    func open(_ r: WaitingRequest) { show(RequestController(relay: r.relay, request: r.request), .request) }

    /// A tap on a banner, or a link on the notification card.
    func open(rid: String, rk: String, page: Store.Page) {
        endDemo()
        guard let relay = Store.relay(rk: rk) else { return sayNotPaired() }
        if page == .unexpected { return path = [.unexpected(.request(rk: rk, rid: rid))] }
        show(RequestController(relay: relay, requestID: rid), page)
    }

    /// While the owner connects an agent, the first request opens by itself: these screens have no list.
    func openWhileConnecting() {
        guard Store.setup?.isOpen == true || path.last == .serverPage(.agent),
              let r = engine.waiting.open.first(where: { !closedCards.contains(AppSheet.card(rk: $0.relay.rk, $0.request.id)) }) else { return }
        open(r)
    }

    func sayNotPaired() { say(PhoneText.notPaired, .init(title: "Pair a relay…", action: .pair)) }

    /// A card never replaces the open one. It waits for it.
    private func show(_ c: RequestController, _ page: Store.Page) {
        demoWasStopped = false
        c.canClose = true
        c.onFinished = { [weak self, weak c] in
            if let c { self?.finished(c) }
        }
        // The app is open already: the home screen shows what is wrong with a key.
        c.onAction = { [weak self, weak c] in
            if $0 == .openApp, let c { self?.close(c) }
        }
        c.start()
        screens.show(.card(c, page: page), first: true)
        showCount(engine.waiting)
    }

    /// Closes only this card. After an answer, the oldest request that still waits comes next.
    private func finished(_ c: RequestController) {
        let id = AppSheet.card(rk: c.relay.rk, c.requestID)
        screens.close(id)
        Task { await refresh() }
        guard c.phase.isEnd else {
            closedCards.insert(id)
            return
        }
        let next = engine.waiting.open.first {
            let other = AppSheet.card(rk: $0.relay.rk, $0.request.id)
            return other != id && !closedCards.contains(other)
        }
        if let next { open(next) }
    }

    private func close(_ c: RequestController) { screens.close(AppSheet.card(rk: c.relay.rk, c.requestID)) }

    /// "Did not expect this?" on a card, which has ended then.
    func help(_ c: RequestController) {
        close(c)
        path = [.unexpected(.request(rk: c.relay.rk, rid: c.requestID))]
    }

    /// The owner closed the sheet that is open. For a card, this answers nothing.
    func closeSheet() {
        guard let s = screens.sheet else { return }
        if case .card(let c, _) = s, !c.phase.isEnd {
            closedCards.insert(s.id)
            UserDefaults.appGroup.set(cardCloses + 1, forKey: Self.closesKey)
        }
        screens.close(s.id)
    }

    private static let closesKey = "cardCloses"
    private var cardCloses: Int { UserDefaults.appGroup.integer(forKey: Self.closesKey) }
    /// `Closing does not deny.` shows under the card for the first 3 closes.
    var showsCloseHint: Bool { cardCloses < 3 }

    /// Tells the open card how many others wait.
    func showCount(_ list: WaitingList) {
        guard case .card(let c, _)? = screens.sheet else { return }
        let others = list.open.filter { $0.relay.rk != c.relay.rk || $0.request.id != c.requestID }.count
        if c.waiting != others { c.waiting = others }
    }

    // MARK: Pairing

    func openLink(_ url: URL) {
        endDemo()
        do {
            let link = try PairingLink(url.absoluteString)
            // These two only wait for a link, and this is one.
            for s in [AppSheet.scan, .paste] { screens.close(s.id) }
            screens.show(.pair(link))
        } catch {
            say(PhoneText.badLink(error))
        }
    }

    /// Returns why it did not work, for the sheet, or nil. The keys come first when there are none.
    func pair(_ link: PairingLink, deviceName: String? = nil) async -> PairError? {
        reloadKeys()
        if !keys.isReady {
            var why = keyObstacle()
            if why == nil { why = await makeMissingKeys(quiet: true) }
            if let why { return PairError(.noKeys, why.fact + (why.sentence.map { (why.fact.hasSuffix(".") ? " " : ". ") + $0 } ?? "")) }
        }
        do {
            if let deviceName {
                do { try Store.setDeviceName(deviceName) } catch { throw PairError(.badDeviceName, "\(error)") }
            }
            let done = try await engine.pair(link, transport: Keys.publicPoint(.transport))
            screens.show(.banners(done.relay, done.offer))
            // The setup has a last screen of its own.
            if Store.setup?.isOpen != true { screens.show(.paired(done.relay)) }
            screens.close(AppSheet.pair(link).id)
            return nil
        } catch {
            return error as? PairError ?? PairError(.other("\(error)"), "\(error)")
        }
    }

    /// Asks about the banners of a relay, now or again. What it can offer comes from its own answer.
    func askBanners(rk: String) async {
        if engine.offer(rk) == nil { await engine.syncPush() }
        guard let relay = Store.relay(rk: rk) else { return }
        guard let offer = engine.offer(rk) else {
            return say(CardText.trouble(.notReached, relay: relay.name, words), .init(title: "Try again", action: .tryAgain))
        }
        screens.show(.banners(relay, offer))
    }

    // MARK: One relay

    /// Shows `Finish on the server` when the relay did not answer.
    @discardableResult
    func remove(_ relay: Relay) async -> PhoneEngine.Removal {
        let r = await engine.remove(relay)
        path.removeAll { $0 == .relay(relay.rk) }
        if let left = RelayPageModel.result(r, relay: relay.name) { say(left, title: "Remove \(relay.name)") }
        return r
    }

    /// The owner's answer to the question about banners. iOS asks its own only after a yes.
    func setBanners(_ on: Bool, rk: String) async {
        async let sent: Void = engine.setBanners(on, rk: rk)
        if on, notices?.permission != .allowed { await allowNotices() }
        await sent
    }

    func relayPage(_ rk: String, in home: HomeSnapshot) -> RelayPageModel? {
        let now = home.time.now
        guard let r = home.relays.first(where: { $0.id == rk }) else { return nil }
        let today = Store.entries.filter { e in
            if case .request(let q) = e.content { return q.rk == rk && Calendar.current.isDate(e.date, inSameDayAs: now) }
            return false
        }
        return RelayPageModel(r, in: home, requestsToday: today.count)
    }

    func trust(_ key: HostKeyToTrust, as name: String) throws {
        objectWillChange.send()
        try Store.trust(key.fingerprint, as: name, relay: key.relay)
    }

    func removeHosts(_ fingerprints: [String]) {
        objectWillChange.send()
        try? Store.removeHosts(fingerprints)
    }

    func renameHost(_ fingerprints: [String], to name: String) throws {
        objectWillChange.send()
        try Store.renameHost(fingerprints, to: name)
    }
}
