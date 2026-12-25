#if canImport(SwiftUI)
import SwiftUI

// The parts of a sheet with a form, on both devices.

/// A text field with its label over it.
public struct FormField: View {
    @FocusState private var isFocused: Bool
    private let label: String
    @Binding private var text: String
    private let mono: Bool
    private let isSecret: Bool
    private let prompt: String
    private let startsFocused: Bool
    private let isPlain: Bool
    private let identifier: String

    /// `isSecret`: for a PIN. It shows dots. `prompt`: gray in the empty field.
    /// `isPlain`: only letters of ASCII make sense in it.
    public init(_ label: String, text: Binding<String>, mono: Bool = false, isSecret: Bool = false, prompt: String = "", startsFocused: Bool = false,
                isPlain: Bool = false, identifier: String = "") {
        (self.startsFocused, self.isPlain, self.identifier) = (startsFocused, isPlain, identifier)
        self.prompt = prompt
        self.label = label
        _text = text
        self.mono = mono
        self.isSecret = isSecret
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        VStack(alignment: .leading, spacing: Theme.Size.groupHeaderGap) {
            NameText(label).textRole(.note).accessibilityHidden(true)
            field
                .textFieldStyle(.plain)
                .textRole(.row, mono: mono)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(isPlain ? .asciiCapable : .default)
                #endif
                .focused($isFocused)
                .onAppear { if startsFocused { isFocused = true } }
                .accessibilityLabel(Text(verbatim: label))
                .accessibilityIdentifier(identifier)
                .padding(.horizontal, Theme.Space.m)
                .frame(minHeight: Theme.Size.hitArea)
                .background(Theme.surface, in: shape)
                .overlay { shape.strokeBorder(isFocused ? Theme.Ink.link : Theme.controlBorder, lineWidth: isFocused ? 2 : 1) }
                // The whole box is the field.
                .contentShape(shape)
                .onTapGesture { isFocused = true }
        }
    }
}

private extension FormField {
    @ViewBuilder var field: some View {
        let prompt = Text(verbatim: prompt).foregroundColor(Theme.Ink.secondary)
        if isSecret { SecureField("", text: $text, prompt: prompt) } else { TextField("", text: $text, prompt: prompt) }
    }
}

#if os(macOS)
public extension View {
    /// The one blue button of a sheet. Return presses it.
    func mainButton() -> some View { buttonStyle(.borderedProminent).tint(Theme.Fill.accent).keyboardShortcut(.defaultAction) }
}
#endif

/// A line under a field: gray, or red with a mark when it says what is wrong.
public struct FieldNote: View {
    private let text: String
    private let isError: Bool

    public init(_ text: String, isError: Bool = false) {
        self.text = text
        self.isError = isError
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            if isError { Icon(.danger, .text, color: Theme.Dot.danger) }
            NameText(text).textRole(.value, color: isError ? Theme.Ink.danger : Theme.Ink.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One wide button that ends a sheet or a step on the iPhone. A destructive one is red text, because
/// a red button would be the loudest thing on the screen.
public struct SheetButton: View {
    public enum Look: Sendable { case primary, neutral, destructive }

    @Environment(\.increasedContrast) private var more
    private let title: String
    private let symbol: Symbols?
    private let look: Look
    private let isReady: Bool
    private let isRunning: Bool
    private let action: () -> Void

    /// `isRunning`: a spinner stands before the title, and the button does nothing.
    public init(_ title: String, symbol: Symbols? = nil, _ look: Look = .primary, isReady: Bool = true, isRunning: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.look = look
        self.isReady = isReady
        self.isRunning = isRunning
        self.action = action
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        Button(action: action) {
            HStack(spacing: Theme.Space.s) {
                if isRunning { ProgressView().tint(ink) } else if let symbol { Icon(symbol, .button) }
                NameText(title).multilineTextAlignment(.center)
            }
            .textRole(.button, color: ink)
            .padding(.horizontal, Theme.Space.m)
            .padding(.vertical, Theme.Space.s)
            .frame(maxWidth: .infinity, minHeight: Theme.Size.button)
            .background(look == .primary ? Theme.Fill.accent : Theme.Fill.neutral, in: shape)
            .overlay { if more, look != .primary { shape.strokeBorder(Theme.controlBorder) } }
        }
        .buttonStyle(PressStyle())
        .disabled(!isReady || isRunning)
        .opacity(isReady ? 1 : Theme.Opacity.notReady)
        .dynamicTypeSize(Theme.TextLimit.button)
    }

    private var ink: Color {
        switch look {
        case .primary: return Theme.Fill.onAccent
        case .neutral: return Theme.Ink.primary
        case .destructive: return Theme.Ink.danger
        }
    }
}

/// How a form ends: on the iPhone one wide button, with Cancel in the bar. On the Mac both at the
/// trailing edge. While it runs, the sheet cannot be closed.
public struct SheetButtons: View {
    private let title: String
    private let isDestructive: Bool
    private let isReady: Bool
    private let isMain: Bool
    private let running: String?
    private let run: () -> Void
    private let cancel: () -> Void

    /// `running`: what happens now. Nil: nothing. `isMain`: false for something that a warning stands
    /// over, so it is not blue on the Mac, and Return does not press it.
    public init(_ title: String, isDestructive: Bool = false, isReady: Bool = true, isMain: Bool = true, running: String? = nil,
                run: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.title = title
        self.isDestructive = isDestructive
        self.isReady = isReady
        self.isMain = isMain
        self.running = running
        self.run = run
        self.cancel = cancel
    }

    public var body: some View {
        #if os(macOS)
        HStack(spacing: Theme.Space.s) {
            if let running {
                ProgressView().controlSize(.small)
                NameText(running).textRole(.note)
            }
            Spacer(minLength: Theme.Space.s)
            Button("Cancel", action: cancel).keyboardShortcut(.cancelAction).disabled(running != nil)
            if isDestructive {
                // Not the default button: Return never deletes anything.
                Button(role: .destructive, action: run) { Text(verbatim: title).foregroundStyle(isReady ? Theme.Ink.danger : Theme.Ink.secondary) }
                    .disabled(!isReady || running != nil)
            } else if !isMain {
                Button(action: run) { Text(verbatim: title) }.disabled(!isReady || running != nil)
            } else {
                Button(action: run) { Text(verbatim: title) }.mainButton().disabled(!isReady || running != nil)
            }
        }
        #else
        SheetButton(running ?? title, isDestructive ? .destructive : .primary, isReady: isReady, isRunning: running != nil, action: run)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: cancel).disabled(running != nil) }
            }
            .interactiveDismissDisabled(running != nil)
        #endif
    }
}
#endif
