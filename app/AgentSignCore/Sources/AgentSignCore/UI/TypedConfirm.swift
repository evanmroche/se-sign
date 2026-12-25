#if canImport(SwiftUI)
import SwiftUI

/// The step before something that cannot be undone: what it does, and a word that the owner types.
/// The button stays off until the word is right. The sheet gives the title of the bar and the padding.
public struct TypedConfirm: View {
    private let question: Words
    private let field: String
    private let word: String
    private let button: String
    private let running: String
    private let run: @MainActor (String) async -> String?
    private let cancel: () -> Void
    @State private var typed: String
    @State private var isRunning = false
    @State private var problem: String?

    /// `run`: gets the typed text, and closes the sheet itself when it worked. It returns what is wrong,
    /// or nil, also when the owner canceled Face ID. `typed`, `problem`: how the form starts.
    public init(_ question: Words, field: String, word: String, button: String, running: String, typed: String = "", problem: String? = nil,
                run: @escaping @MainActor (String) async -> String?, cancel: @escaping () -> Void) {
        self.question = question
        self.field = field
        self.word = word
        self.button = button
        self.running = running
        self.run = run
        self.cancel = cancel
        _typed = State(initialValue: typed)
        _problem = State(initialValue: problem)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                NameText(question.fact).textRole(.act).accessibilityAddTraits(.isHeader)
                if let s = question.sentence { NameText(s).textRole(.value, color: Theme.Ink.secondary) }
            }
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                FormField(field, text: $typed, mono: true)
                if let problem { FieldNote(problem, isError: true) }
            }
            .disabled(isRunning)
            SheetButtons(button, isDestructive: true, isReady: KeyNames.confirmationMatches(typed: typed, name: word),
                         running: isRunning ? running : nil, run: start, cancel: cancel)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func start() {
        isRunning = true
        problem = nil
        Task {
            problem = await run(typed)
            isRunning = false
        }
    }
}
#endif
