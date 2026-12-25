#if canImport(SwiftUI)
import SwiftUI

/// A new key: what it is for, a label, and the name that the two make. The sheet gives the title of
/// the bar and the padding.
public struct KeyForm: View {
    private let kinds: [KeyKind]
    private let note: String?
    private let name: (KeyKind, String) -> KeyRules.NewName
    private let make: @MainActor (KeyKind, String) async -> String?
    private let cancel: () -> Void
    @State private var kind: KeyKind
    @State private var label: String
    @State private var isRunning = false
    @State private var problem: String?
    /// The owner tapped the button, so a name that is in use is now an error.
    @State private var tried = false

    /// `name`: the rule of this device (`KeyRules.newName`). `make`: closes the sheet itself when it
    /// worked, and returns what is wrong, or nil. `kind`, `label`, `problem`: how the form starts.
    public init(_ kinds: [KeyKind] = KeyKind.allCases, note: String? = nil, kind: KeyKind? = nil, label: String = "", problem: String? = nil,
                name: @escaping (KeyKind, String) -> KeyRules.NewName, make: @escaping @MainActor (KeyKind, String) async -> String?,
                cancel: @escaping () -> Void) {
        self.kinds = kinds
        self.note = note
        self.name = name
        self.make = make
        self.cancel = cancel
        _kind = State(initialValue: kind ?? kinds.first ?? .login)
        _label = State(initialValue: label)
        _problem = State(initialValue: problem)
    }

    public var body: some View {
        let result = name(kind, label)
        VStack(alignment: .leading, spacing: Theme.Space.l) {
            kindPicker
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                FormField("Label", text: $label)
                nameLine(result)
                if let note { FieldNote(note) }
                if let problem { FieldNote(problem, isError: true) }
            }
            SheetButtons("Make key", isReady: result.canTry, running: isRunning ? "Making the key" : nil, run: { start(result) }, cancel: cancel)
        }
        .disabled(isRunning)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: label) { changed() }
        .onChange(of: kind) { changed() }
    }

    private func changed() {
        tried = false
        problem = nil
    }

    private func start(_ result: KeyRules.NewName) {
        tried = true
        problem = nil
        guard result.name != nil else { return }
        isRunning = true
        Task {
            problem = await make(kind, label)
            isRunning = false
        }
    }

    @ViewBuilder private func nameLine(_ result: KeyRules.NewName) -> some View {
        if case .ok(let n) = result {
            (Text("Name: ") + Text(verbatim: n).font(TextRole.value.font(mono: true)).foregroundStyle(Theme.Ink.primary))
                .textRole(.value, color: Theme.Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            FieldNote(result.text, isError: tried || !result.canTry)
        }
    }

    #if os(macOS)
    private var kindPicker: some View {
        Picker("Kind", selection: $kind) {
            ForEach(kinds, id: \.self) { Text(verbatim: $0.shortLabel).tag($0) }
        }
        .pickerStyle(.segmented)
        .tint(Theme.Fill.accent)
        .labelsHidden()
    }
    #else
    private var kindPicker: some View {
        VStack(spacing: 0) {
            ForEach(kinds, id: \.self) { k in
                if k != kinds.first { Hairline(inset: Theme.Space.l) }
                Button { kind = k } label: {
                    HStack(spacing: Theme.Space.m) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: k.shortLabel).textRole(.row)
                            Text(verbatim: SetupModel.use(k)).textRole(.note)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(.copied).textRole(.button, color: Theme.Ink.link).opacity(k == kind ? 1 : 0).accessibilityHidden(true)
                    }
                    .padding(.horizontal, Theme.Space.l)
                    .padding(.vertical, Theme.rowPadding.top)
                }
                .buttonStyle(PressStyle())
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(k == kind ? [.isButton, .isSelected] : .isButton)
            }
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.block, style: .continuous))
    }
    #endif
}

extension KeyRules.NewName {
    /// The button works: it makes the key, or says that a label is missing.
    var canTry: Bool {
        switch self {
        case .ok, .needsLabel: return true
        case .exists, .tooLong, .badCharacters, .full: return false
        }
    }
}

public extension KeyKind {
    /// For a list of kinds.
    var shortLabel: String { self == .sshCA ? "SSH access" : label }
}
#endif
