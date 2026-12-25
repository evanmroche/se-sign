import Foundation

/// One kind of call to the paired relays. No relay waits for another one, and each relay has at most
/// one call of the kind at a time.
///
/// `run(_:again:)` with `again` during a call starts one more after it, and the answer that comes first
/// is dropped: it can be from before the change that the caller wants to see. An answer of a relay that
/// is no longer paired is dropped too.
@MainActor
public final class RelayLane<Answer> {
    private struct Run {
        var task: Task<Void, Never>
        var again = false
    }

    private var runs: [String: Run] = [:]
    private let limit: TimeInterval?
    private let paired: (String) -> Relay?
    private let ask: @Sendable (Relay) async throws -> Answer
    private let took: (Relay, Result<Answer, Error>) -> Void

    /// `limit`: how long one call may take. `paired`: the relay as it is stored now.
    init(limit: TimeInterval? = nil, paired: @escaping (String) -> Relay?, ask: @escaping @Sendable (Relay) async throws -> Answer,
         took: @escaping (Relay, Result<Answer, Error>) -> Void) {
        self.limit = limit
        self.paired = paired
        self.ask = ask
        self.took = took
    }

    /// Asks the relays, and returns after the last answer. Each answer counts when it comes.
    func run(_ rks: [String], again: Bool = false) async {
        let tasks = rks.map { start($0, again: again) }
        for t in tasks { await t.value }
    }

    /// Drops the answer of a call that is under way, and asks again.
    func restart(_ rk: String) { runs[rk]?.again = true }

    private func start(_ rk: String, again: Bool) -> Task<Void, Never> {
        if let run = runs[rk] {
            if again { runs[rk]?.again = true }
            return run.task
        }
        let task = Task { await self.go(rk) }
        runs[rk] = Run(task: task)
        return task
    }

    private func go(_ rk: String) async {
        defer { runs[rk] = nil }
        while let relay = paired(rk) {
            runs[rk]?.again = false
            let answer: Result<Answer, Error>
            do { answer = .success(try await timed(relay)) } catch { answer = .failure(error) }
            if runs[rk]?.again == true { continue }
            // The stored relay can have changed in the meantime.
            if let now = paired(rk) { took(now, answer) }
            return
        }
    }

    private func timed(_ relay: Relay) async throws -> Answer {
        guard let limit else { return try await ask(relay) }
        let ask = ask
        return try await within(limit, relay: relay.name) { try await ask(relay) }
    }
}

/// The result of a call to a relay, or the error of a relay that did not answer in time.
func within<T>(_ seconds: TimeInterval, relay: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask(operation: work)
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            var e = RelayError("Cannot reach \(relay): no answer in \(Int(seconds)) seconds")
            e.unreachable = true
            e.network = .timedOut
            e.waited = Int(seconds)
            throw e
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
