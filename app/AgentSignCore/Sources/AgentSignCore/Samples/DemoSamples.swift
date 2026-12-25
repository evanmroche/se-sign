#if DEBUG && (os(macOS) || targetEnvironment(simulator))
import Foundation

extension DemoRun {
    /// A card that stands still, in one of its phases. It asks nobody.
    public static func sample(_ e: DemoExample, _ phase: DemoController.Phase = .open, left: Int = 48, details: Bool = false) -> DemoRun {
        DemoRun(DemoController(e, showDetails: details, phase: phase, left: left, words: .iPhone, now: { Sample.now }, newPrompt: { NobodyIsAsked() }))
    }
}

private final class NobodyIsAsked: DemoAsking {
    let isUsable = false
    func ask() async -> Bool { false }
    nonisolated func stop() {}
}
#endif
