import Foundation

/// The requests of an open notification, one card at a time and the oldest first. iOS gives a new
/// push to the card that is open. It must not take the place of the request that the owner reads.
@MainActor
public final class NotificationCards: ObservableObject {
    public struct Item {
        /// The ID of the notification.
        public var notification: String
        public var relay: Relay
        public var rid: String
        public var exp: Int?
        /// What the service extension fetched. The controller checks its signature again.
        public var cached: SignedResponse?

        public init(notification: String, relay: Relay, rid: String, exp: Int? = nil, cached: SignedResponse? = nil) {
            self.notification = notification
            self.relay = relay
            self.rid = rid
            self.exp = exp
            self.cached = cached
        }

        fileprivate func isSame(_ o: Item) -> Bool { rid == o.rid && relay.rk == o.relay.rk }
    }

    /// The card on the screen. It stays after the last request, until the notification is gone.
    @Published public private(set) var current: RequestController?
    private var item: Item?
    private var queue: [Item] = []
    private let make: (Item) -> RequestController
    private let removeBanner: (String) -> Void
    private let close: () -> Void
    private let now: () -> Date

    /// `removeBanner` gets the ID of a notification whose request is done. `close`: no request waits.
    public init(make: @escaping (Item) -> RequestController, removeBanner: @escaping (String) -> Void, close: @escaping () -> Void,
                now: @escaping () -> Date = { Date() }) {
        self.make = make
        self.removeBanner = removeBanner
        self.close = close
        self.now = now
    }

    public func add(_ new: Item) {
        // iOS gives the same notification again when its text changed.
        guard !([item].compactMap { $0 } + queue).contains(where: new.isSame) else { return }
        guard item != nil else { return show(new) }
        queue.append(new)
        count()
        guard let exp = new.exp else { return }
        // A request that ends in the queue waits no more.
        let left = max(0, TimeInterval(exp) - now().timeIntervalSince1970)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(min(left, 3600)))
            self?.count()
        }
    }

    private func show(_ i: Item) {
        let c = make(i)
        item = i
        c.onFinished = { [weak self, weak c] in
            if let c { self?.finished(c) }
        }
        current = c
        count()
        c.start()
    }

    /// A card that is done closes only itself.
    private func finished(_ c: RequestController) {
        guard c === current, let done = item else { return }
        item = nil
        removeBanner(done.notification)
        dropEnded()
        if queue.isEmpty { close() } else { show(queue.removeFirst()) }
    }

    private func dropEnded() {
        queue.removeAll { $0.exp.map { TimeInterval($0) <= now().timeIntervalSince1970 } ?? false }
    }

    private func count() {
        dropEnded()
        if let current, current.waiting != queue.count { current.waiting = queue.count }
    }
}
