#if canImport(SwiftUI)
import SwiftUI

/// The last look before a pairing: which relay, where it is, and the name of this device there. All
/// errors show here. The sheet gives the title of the bar and the padding.
public struct PairForm: View {
    private let relay: String
    private let address: String
    private let words: DeviceWords
    private let needsKeys: Bool
    private let pair: @MainActor (String) async -> PairError?
    private let showRelay: (String) -> Void
    private let openSettings: () -> Void
    private let scan: () -> Void
    private let close: () -> Void
    @State private var device: String
    @State private var isRunning: Bool
    @State private var problem: PairProblem?

    /// `device`: the stored name of this device. `needsKeys`: the keys are made first, and it turns to false
    /// when they are there. `pair`: closes the sheet itself when it worked, else it returns why not.
    /// `showRelay`: opens the relay with this rk. `error`, `isRunning`: how the form starts.
    public init(relay: String, address: String, device: String, words: DeviceWords, needsKeys: Bool = false, error: PairError? = nil, isRunning: Bool = false,
                pair: @escaping @MainActor (String) async -> PairError?, showRelay: @escaping (String) -> Void,
                openSettings: @escaping () -> Void = {}, scan: @escaping () -> Void = {}, close: @escaping () -> Void) {
        self.relay = relay
        self.address = address
        self.words = words
        self.needsKeys = needsKeys
        self.pair = pair
        self.showRelay = showRelay
        self.openSettings = openSettings
        self.scan = scan
        self.close = close
        _device = State(initialValue: device)
        _isRunning = State(initialValue: isRunning)
        _problem = State(initialValue: error.map { PairProblem($0, relay: relay, device: device, words) })
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            FactGroup([CheckedRow("Relay", relay), CheckedRow("Address", address)])
            if canPair {
                FormField("Name of this \(words.device.rawValue) on the relay", text: $device).disabled(isRunning)
                if DeviceName.typed(device) == nil, !device.isEmpty { FieldNote(DeviceName.refusal, isError: true) }
            }
            if let problem {
                explain(problem)
            } else if !words.isMac {
                FieldNote(PairProblem.note(relay: relay))
            }
            if canPair {
                SheetButtons(problem?.button ?? "Pair", isReady: DeviceName.typed(device) != nil,
                             running: isRunning ? (needsKeys ? "Making keys" : "Pairing") : nil, run: start, cancel: close)
            } else if let problem {
                EndButtons(problem, end: { end(problem.step) }, cancel: close)
                if let r = problem.restart { restart(r) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func explain(_ p: PairProblem) -> some View {
        if let alarm = p.alarm { AlarmBlock(alarm) } else { ProblemBlock(p.words) }
        if p.canOpenSettings { CardLink(text: CardText.turnOnInSettings, identifier: "pair.settings", action: openSettings) }
        if p.mayHaveArrived, p.restart == nil { ProblemBlock(CardText.beforePairingAgain) }
    }

    /// Under the way out, because it is another decision.
    private func restart(_ w: Words) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            Hairline().padding(.vertical, Theme.Space.xs)
            NameText(w.fact).textRole(.resultTitle).accessibilityAddTraits(.isHeader)
            ProblemBlock(CardText.beforePairingAgain)
            if let s = w.sentence { FieldNote(s) }
            if let c = w.command { CommandRow(c) }
            #if os(iOS)
            SheetButton(PairProblem.scanTitle, symbol: .camera, .neutral, action: scan)
            #endif
        }
    }

    private var canPair: Bool { problem.map { $0.step == .tryAgain } ?? true }

    private func end(_ step: PairProblem.Step) {
        switch step {
        case .showRelay(let rk): showRelay(rk)
        case .scan: scan()
        case .tryAgain, .close: close()
        }
    }

    private func start() {
        isRunning = true
        problem = nil
        // The name that is sent now. The owner cannot change it until the answer.
        let name = device
        Task {
            problem = await pair(name).map { PairProblem($0, relay: relay, device: DeviceName.typed(name) ?? name, words) }
            isRunning = false
        }
    }
}

/// What is wrong, or what to look at, and the command for it on a line of its own.
public struct ProblemBlock: View {
    private let words: Words
    public init(_ words: Words) { self.words = words }

    public var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            FieldNote([words.fact, words.sentence].compactMap { $0 }.joined(separator: " "), isError: words.tone == .danger)
            if let c = words.command { CommandRow(c) }
        }
    }
}

/// A danger that the owner must not read as a small mistake.
private struct AlarmBlock: View {
    private let words: Words
    init(_ words: Words) { self.words = words }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                Image(.danger).imageScale(.large).accessibilityHidden(true)
                NameText(words.fact)
            }
            .textRole(.resultTitle, color: Theme.Ink.danger)
            .accessibilityElement(children: .combine)
            if let s = words.sentence { NameText(s).textRole(.value) }
            if let c = words.command { CommandRow(c) }
        }
        .padding(Theme.Space.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.Tint.danger, in: RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
    }
}

/// The end of a form that has nothing more to do. Only one button closes it.
private struct EndButtons: View {
    let problem: PairProblem
    let end: () -> Void
    let cancel: () -> Void

    init(_ problem: PairProblem, end: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.problem = problem
        self.end = end
        self.cancel = cancel
    }

    var body: some View {
        #if os(macOS)
        HStack {
            Spacer()
            Button(action: end) { Text(verbatim: problem.button) }.mainButton()
        }
        #else
        let closes = problem.step == .close, scans = problem.step == .scan
        SheetButton(problem.button, symbol: scans ? .camera : nil, closes ? .neutral : .primary, action: end)
            .toolbar { if !closes { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } } }
        #endif
    }
}
#endif
