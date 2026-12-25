import CryptoKit
import Foundation

/// What the owner gives for a new upload key: the text of the file, and the two IDs.
public struct UploadKeyForm {
    public var pem = ""
    public var keyID = ""
    public var issuer = ""

    public init(pem: String = "", keyID: String = "", issuer: String = "") { (self.pem, self.keyID, self.issuer) = (pem, keyID, issuer) }

    public enum Problem: Error, Equatable {
        case notAKey, keyID, issuer, noEnclave
        /// The file with the setting cannot be read, so nothing was changed.
        case damaged
        case notSaved

        public var text: String {
            switch self {
            case .notAKey: return "This is not an App Store Connect key."
            case .keyID: return "A key ID has 10 letters and digits."
            case .issuer: return "That is not an issuer ID. Copy it from the page Integrations."
            case .noEnclave: return "This Mac has no Secure Enclave, so it cannot keep the key."
            case .damaged: return "The key was not added. Correct the file phone-delivery.json first, or delete it."
            case .notSaved: return "The key was not added. This Mac could not save it."
            }
        }
    }

    /// App Store Connect gives a P-256 key, a key ID of 10 letters and digits, and an issuer ID that is a UUID.
    public static func isKey(_ pem: String) -> Bool { (try? P256.Signing.PrivateKey(pemRepresentation: pem)) != nil }

    public var problem: Problem? {
        if !Self.isKey(pem) { return .notAKey }
        if keyID.range(of: #"\A[A-Z0-9]{10}\z"#, options: .regularExpression) == nil { return .keyID }
        return UUID(uuidString: issuer) == nil ? .issuer : nil
    }

    /// The ID in the name that Apple gives the file: AuthKey_4K7Q2MX9RT.p8.
    static func keyID(inFile name: String) -> String {
        guard name.hasPrefix("AuthKey_"), name.hasSuffix(".p8") else { return "" }
        return String(name.dropFirst("AuthKey_".count).dropLast(".p8".count))
    }
}

#if os(macOS)
import AgentSignCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Adds the key of App Store Connect. Its text stays in this sheet and goes only to the action.
struct UploadKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var form: UploadKeyForm
    @State private var file: String
    @State private var problem: UploadKeyForm.Problem?
    @State private var isRunning = false
    private enum Field { case keyID, issuer }
    @FocusState private var focus: Field?
    private let phone: PhoneWay
    private let add: @MainActor (UploadKeyForm) async -> UploadKeyForm.Problem?

    /// `form`, `file`, `problem`: how the sheet starts.
    init(phone: PhoneWay, form: UploadKeyForm = .init(), file: String = "", problem: UploadKeyForm.Problem? = nil,
         add: @escaping @MainActor (UploadKeyForm) async -> UploadKeyForm.Problem?) {
        (self.phone, self.add) = (phone, add)
        _form = State(initialValue: form)
        _file = State(initialValue: file)
        _problem = State(initialValue: problem)
    }

    private var isReady: Bool { !form.pem.isEmpty && problem != .notAKey && !form.keyID.isEmpty && !form.issuer.isEmpty }

    var body: some View {
        DeskSheet("Add upload key", "Choose the file AuthKey_….p8 from App Store Connect.") {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                HStack(spacing: Theme.Space.s) {
                    Button("Choose file…", action: choose)
                    // The name of a file that the owner chose, cut only where it is drawn.
                    Text(verbatim: file).textRole(.note, mono: true, color: Theme.Ink.primary).lineLimit(1).truncationMode(.middle).help(file)
                }
                note(for: .notAKey)
                if problem != .notAKey {
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        FormField("Key ID", text: $form.keyID, mono: true).focused($focus, equals: .keyID)
                        note(for: .keyID)
                    }
                    VStack(alignment: .leading, spacing: Theme.Space.s) {
                        FormField("Issuer ID", text: $form.issuer, mono: true, prompt: "From the page Integrations").focused($focus, equals: .issuer)
                        note(for: .issuer)
                    }
                    NameText("This Mac encrypts the key. Only this Mac can open it. Delete the file after that."
                        + (phone.sendsAlone ? " Each upload then needs your \(phone.opener) again." : "")).textRole(.value, color: Theme.Ink.secondary)
                    if let problem, ![.keyID, .issuer].contains(problem) { FieldNote(problem.text, isError: true) }
                }
            }
            .disabled(isRunning)
            SheetFooter {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isRunning)
                Button("Add key", action: save).mainButton().disabled(!isReady || isRunning || [.keyID, .issuer].contains(problem))
            }
        }
        // The file gives the key ID, so the owner types the other one. A sheet takes the focus only after it is there.
        .task { if !form.keyID.isEmpty { focus = .issuer } }
        .onChange(of: form.keyID) { if problem == .keyID { problem = nil } }
        .onChange(of: form.issuer) { if problem == .issuer { problem = nil } }
    }

    @ViewBuilder private func note(for p: UploadKeyForm.Problem) -> some View {
        if problem == p { FieldNote(p.text, isError: true) }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "p8") ?? .data]
        panel.allowsOtherFileTypes = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        file = url.lastPathComponent
        // A key has some hundred bytes.
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        form.pem = size < 10_000 ? (try? String(contentsOf: url, encoding: .utf8)) ?? "" : ""
        problem = UploadKeyForm.isKey(form.pem) ? nil : .notAKey
        let id = UploadKeyForm.keyID(inFile: file)
        if !id.isEmpty { form.keyID = id }
        if problem == nil { focus = form.keyID.isEmpty ? .keyID : .issuer }
    }

    private func save() {
        var clean = form
        clean.keyID = form.keyID.trimmingCharacters(in: .whitespacesAndNewlines)
        clean.issuer = form.issuer.trimmingCharacters(in: .whitespacesAndNewlines)
        problem = clean.problem
        guard problem == nil else { return }
        isRunning = true
        Task { @MainActor in
            problem = await add(clean)
            isRunning = false
            if problem == nil { dismiss() }
        }
    }
}
#endif
