#if os(macOS)
import AgentSignCore
import SwiftUI

/// The words for a relay in the list and in its open row. Plain values in and out.
extension DeskSnapshot.RelayInfo {
    /// The mark and the second line of the row.
    func state(_ time: ListTime) -> (level: StatusMark.Level, text: String) {
        if unpaired { return (.danger, "Does not know this Mac. Pair it again.") }
        switch reachable {
        case nil: return (.checking, "Checking")
        case true?:
            if keysStale { return (.notice, "Has an old key list. Agent Sign sends it again.") }
            return (.ok, viaLocal ? "Connected on this Mac, without the internet" : "Connected")
        case false?:
            switch trouble {
            case .wrongSigner?: return (.danger, "The answer is not from \(name).")
            case .relayIsNewer?: return (.notice, "Runs a newer Agent Sign. Update this Mac.")
            case .relayIsOlder?: return (.notice, "Needs an update")
            default: return (.notice, "Cannot reach. " + (lastAnswer.map { "Last answer \(time.moment($0))" } ?? "Never answered"))
            }
        }
    }

    /// Our own words for the last error, and the text as it came.
    var reason: (text: String, raw: String?)? {
        guard reachable == false, let trouble else { return nil }
        return (CardText.trouble(trouble, relay: name, .mac).fact, problem)
    }

    var keyList: String {
        guard keysStale else { return "Up to date" }
        if let k = heldKey { return CardText.trouble(.keyHeld(k), relay: name, .mac).fact + " Agent Sign tries again every 5 minutes." }
        return "Not sent. Agent Sign tries again every 30 seconds."
    }

    /// "2 s ago". Never "0 s".
    static func ago(_ d: Date, _ now: Date) -> String {
        let s = max(1, Int(now.timeIntervalSince(d)))
        return s < 60 ? "\(s) s ago" : s < 3600 ? "\(s / 60) min ago" : "\(s / 3600) h ago"
    }
}

/// What is left to do after a relay was removed here. nil: nothing.
func removalRest(_ r: DeskKeyManager.Removal) -> Words? {
    let name = r.relay.name
    guard r.staysThere else {
        return r.trouble == .removedNotSaved ? Words(.notice, "Removed \(name)", "\(name) could not save it yet. Check its disk.") : nil
    }
    let why = r.trouble?.isNoAnswer == false ? "\(name) did not remove this Mac, so it is still on its list." : "\(name) did not answer, so it still has this Mac on its list."
    guard let command = r.command else {
        // Paired before the desk stored its name there.
        return Words(.notice, "Finish on the server", "\(why) Find this Mac with this command on \(name), then remove it there:", command: "sudo agent-sign devices")
    }
    return Words(.notice, "Finish on the server", "\(why) Run this on \(name):", command: command)
}

/// The paired relays.
struct RelaysPage: View {
    @EnvironmentObject private var navigation: DeskNavigation
    @State private var removing: DeskSnapshot.RelayInfo?
    let desk: DeskSnapshot
    let actions: DeskActions

    var body: some View {
        DeskPage("Relays", rows: desk.relays.map { DeskNavigation.relayRow($0.rk) }) {
            if desk.relays.isEmpty {
                EmptyPage(symbol: .relay, title: "No relays yet", text: "A relay sends requests to this Mac.")
                Button("Pair a relay…", action: pair).buttonStyle(.borderedProminent).tint(Theme.Fill.accent).frame(maxWidth: .infinity)
            } else {
                DeskGroup {
                    DeskRows(desk.relays) { DeskNavigation.relayRow($0.rk) } row: { r in
                        RelayRow(relay: r, isBusy: desk.keyBusy, actions: actions, pair: pair) { removing = r }
                    }
                }
            }
        } action: {
            if !desk.relays.isEmpty { Button(action: pair) { Label("Pair a relay…", symbol: .add) } }
        }
        .sheet(isPresented: $navigation.wantsPairing) {
            PairSheet(desk: desk, actions: actions) { navigation.wantsPairing = false }
        }
        .background(Color.clear.sheet(item: $removing) { r in
            RemoveRelaySheet(relay: r, actions: actions) { removing = nil }
        })
    }

    private func pair() { navigation.wantsPairing = true }
}

private struct RelayRow: View {
    @Environment(\.now) private var now
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    /// For a moment after "Try again", so that a click shows something also when nothing changes.
    @State private var asking = false
    @State private var isSending = false
    @State private var sent: String?
    @State private var problem: String?
    let relay: DeskSnapshot.RelayInfo
    let isBusy: Bool
    let actions: DeskActions
    let pair: () -> Void
    let remove: () -> Void

    var body: some View {
        let state = asking ? (.checking, "Checking") : relay.state(ListTime(now: now(), locale: locale, timeZone: timeZone))
        OpenRow(DeskNavigation.relayRow(relay.rk), copies: address) { _ in
            RowLabel(relay.name, state.1) { StatusMark(state.0) } trailing: {
                if relay.unpaired { RowButton.Room(title: pairAgain) }
            }
        } facts: {
            if let why = relay.reason { OpenFact("Reason", why.text, second: why.raw.map { CutText($0).shown }) }
            OpenFact("Address", address, copies: true)
            OpenFact("Relay ID", relay.rk, mono: true, copies: true)
            lastAnswer
            OpenFact("Key list", relay.keyList)
            OpenButtons {
                action
                if let sent { Text(verbatim: sent).textRole(.note) }
            } destructive: {
                DangerButton("Remove…", action: remove).disabled(isBusy)
            }
            if let problem { FieldNote(problem, isError: true).padding(.bottom, Theme.Space.m).padding(.trailing, Theme.rowPadding.trailing) }
        }
        .rowButton(relay.unpaired ? pairAgain : nil, action: pair)
        // An old answer says nothing about the list of now.
        .onChange(of: relay) { problem = nil }
    }

    private var pairAgain: String { "Pair again…" }
    private var address: String { URL(string: relay.url).map(PairProblem.address) ?? relay.url }

    @ViewBuilder private var lastAnswer: some View {
        if relay.reachable == true {
            // Only this line changes each second.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if let d = actions.lastAnswer(relay.rk) { OpenFact("Last answer", DeskSnapshot.RelayInfo.ago(d, now())) }
            }
        } else if let d = relay.lastAnswer {
            OpenFact("Last answer", ListTime(now: now(), locale: locale, timeZone: timeZone).moment(d))
        }
    }

    @ViewBuilder private var action: some View {
        if relay.reachable == true {
            Button("Send keys again", action: send).disabled(isBusy || isSending)
            if isSending { ProgressView().controlSize(.small) }
        } else if !relay.unpaired {
            Button("Try again") {
                actions.tryAgain()
                asking = true
                Task {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    asking = false
                }
            }
            .disabled(asking)
        }
    }

    private func send() {
        isSending = true
        problem = nil
        Task { @MainActor in
            let why = await actions.sendKeys(relay.rk)
            isSending = false
            // After the change of the row, which takes an old problem away.
            await Task.yield()
            problem = why
            guard why == nil else { return }
            sent = "Sent"
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            sent = nil
        }
    }
}

/// Asks, removes, and says what is left to do on the server.
struct RemoveRelaySheet: View {
    @State private var isRunning = false
    @State private var rest: Words?
    @State private var problem: String?
    private let relay: DeskSnapshot.RelayInfo
    private let actions: DeskActions
    private let close: () -> Void

    /// `rest`: how it starts, for a sample.
    init(relay: DeskSnapshot.RelayInfo, actions: DeskActions, rest: Words? = nil, close: @escaping () -> Void) {
        self.relay = relay
        self.actions = actions
        self.close = close
        _rest = State(initialValue: rest)
    }

    var body: some View {
        if let rest {
            DeskSheet("Remove \(relay.name)") { SheetEnd(rest, close: close) }
        } else {
            DeskSheet("Remove \(relay.name)?", "\(relay.name) can no longer ask this Mac for signatures. To use it again, you pair it again on the server.") {
                if let problem { FieldNote(problem, isError: true) }
                SheetButtons("Remove", isDestructive: true, running: isRunning ? "Removing" : nil, run: run, cancel: close)
            }
        }
    }

    private func run() {
        isRunning = true
        problem = nil
        Task { @MainActor in
            let r = await actions.removeRelay(relay.rk)
            isRunning = false
            switch r {
            case .success(let r):
                rest = removalRest(r)
                if rest == nil { close() }
            case .failure(let e): problem = KeyEnd("", failed: e).words.sentence
            }
        }
    }
}
#endif
