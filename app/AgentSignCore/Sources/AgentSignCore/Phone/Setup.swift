import Foundation

/// The parts of the first start, in their order. The owner can skip each one.
public enum SetupStep: String, Codable, CaseIterable, Sendable { case keys, pair, banners, agent }

/// What this iPhone remembers about the first start.
public struct SetupState: Codable, Equatable, Sendable {
    /// The setup shows in place of the home screen.
    public var isOpen: Bool
    public var skipped: Set<SetupStep>

    public init(isOpen: Bool = false, skipped: Set<SetupStep> = []) {
        self.isOpen = isOpen
        self.skipped = skipped
    }
}

/// The setup screen.
public struct SetupModel: Equatable {
    public enum StepState: Equatable, Sendable {
        case done, now, skipped
        /// It comes after another step.
        case later
    }

    public struct Step: Equatable, Identifiable {
        public var step: SetupStep
        public var state: StepState
        public var id: SetupStep { step }
    }

    /// One of the keys that the first step makes, and what it is for.
    public struct Key: Equatable, Identifiable {
        public var name: String
        public var use: String
        public var id: String { name }
    }

    public var steps: [Step]
    /// Nil: nothing is left, so the last screen shows.
    public var current: SetupStep? { steps.first { $0.state == .now }?.step }

    public static let keysText = "Your yes is signed with a key. Keys never leave this iPhone."
    public static let keys = PhoneKey.defaults.map { Key(name: $0.label, use: use($0.kind)) }

    /// What a kind of key is for.
    public static func use(_ kind: KeyKind?) -> String {
        switch kind {
        case .login?, nil: return "Log in to your servers"
        case .git?: return "Sign your commits and tags"
        case .sshCA?: return "Let your server log in to others for a time you pick"
        }
    }

    /// Nothing is left, and no relay is paired, so there is no last screen to show.
    public var isEmpty: Bool { current == nil && !steps.contains { $0.step == .pair && $0.state == .done } }
    /// The owner wants banners, and iOS says no.
    public var noticesDenied: Bool

    init(_ state: SetupState, keysReady: Bool, relays: [RelayState], notices: NoticeSettings?) {
        // Not known is no reason to stop here.
        let permission = notices?.permission ?? .allowed, wanted = relays.contains { $0.banners.isWanted }
        noticesDenied = wanted && permission == .denied
        var hasNow = false
        steps = SetupStep.allCases.map { step in
            let isDone: Bool
            switch step {
            case .keys: isDone = keysReady
            case .pair: isDone = !relays.isEmpty
            // A relay that can send none leaves nothing to choose.
            // Its first request says that the agent is connected.
            case .agent: isDone = relays.contains(where: \.hasAsked)
            case .banners: isDone = relays.contains { $0.banners != .notAsked } && (!wanted || permission == .allowed)
            }
            if isDone { return Step(step: step, state: .done) }
            if state.skipped.contains(step) { return Step(step: step, state: .skipped) }
            // The last two belong to a relay, so with none there is nothing to do now.
            if hasNow || (step != .pair && step != .keys && relays.isEmpty) { return Step(step: step, state: .later) }
            hasNow = true
            return Step(step: step, state: .now)
        }
    }
}
