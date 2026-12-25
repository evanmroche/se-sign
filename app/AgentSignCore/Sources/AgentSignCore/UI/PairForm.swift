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
    private let close: () -> Void
    @State private var device: String
    @State private var isRunning: Bool
    @State private var problem: PairProblem?

    /// `device`: the stored name of this device. `needsKeys`: the keys are made first, and it turns to false
    /// when they are there. `pair`: closes the sheet itself when it worked, else it returns why not.
    /// `showRelay`: opens the relay with this rk. `error`, `isRunning`: how the form starts.
    public init(relay: String, address: String, device: String, words: DeviceWords, needsKeys: Bool = false, error: PairError? = nil, isRunning: Bool = false,
                pair: @escaping @MainActor (String) async -> PairError?, showRelay: @escaping (String) -> Void,
                openSettings: @escaping () -> Void = {}, close: @escaping () -> Void) {
        self.relay = relay
        self.address = address
        self.words = words
        self.needsKeys = needsKeys
        self.pair = pair
        self.showRelay = showRelay
        self.openSettings = openSettings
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
                ProblemBlock(problem.words)
                if problem.canOpenSettings {
                    CardLink(text: CardText.turnOnInSettings, identifier: "pair.settings", action: openSettings)
                }
                if problem.mayHaveArrived { ProblemBlock(CardText.beforePairingAgain) }
            } else {
                FieldNote(PairProblem.note(relay: relay, words))
            }
            if canPair {
                SheetButtons(problem?.button ?? "Pair", isReady: DeviceName.typed(device) != nil,
                             running: isRunning ? (needsKeys ? "Making keys" : "Pairing") : nil, run: start, cancel: close)
            } else if let problem {
                EndButtons(problem.button, end: { end(problem.step) }, cancel: close)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var canPair: Bool { problem.map { $0.step == .tryAgain } ?? true }

    private func end(_ step: PairProblem.Step) {
        if case .showRelay(let rk) = step { showRelay(rk) } else { close() }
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

/// The end of a form that has nothing more to do.
private struct EndButtons: View {
    let title: String
    let end: () -> Void
    let cancel: () -> Void

    init(_ title: String, end: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.title = title
        self.end = end
        self.cancel = cancel
    }

    var body: some View {
        #if os(macOS)
        HStack {
            Spacer()
            Button(action: end) { Text(verbatim: title) }.keyboardShortcut(.defaultAction)
        }
        #else
        SheetButton(title, .neutral, action: end)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel) } }
        #endif
    }
}
#endif
