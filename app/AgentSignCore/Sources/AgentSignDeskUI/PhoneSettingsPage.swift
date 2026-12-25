#if os(macOS)
import AgentSignCore
import SwiftUI

/// The sheet over the settings of the iPhone app.
enum PhoneSheet: String, Identifiable {
    case addKey, sendAlone, removeKey
    var id: Self { self }
}

/// Which sheet is open. The settings window holds it, so that the page Updates can open one.
@MainActor
final class PhoneSheets: ObservableObject {
    @Published var open: PhoneSheet?
    init(_ open: PhoneSheet? = nil) { self.open = open }
}

/// How the iPhone gets a new version. No control here submits an app to the App Store.
struct PhoneSettings: View {
    let phone: PhoneWay
    let actions: DeskActions
    @ObservedObject var sheets: PhoneSheets
    @Environment(\.now) private var now
    @Environment(\.locale) private var locale
    @Environment(\.timeZone) private var timeZone
    /// Why the last change did not work.
    @State private var problem: String?
    @State private var isBusy = false

    var body: some View {
        Section {
            if phone.readable {
                Picker("How the iPhone app gets there", selection: Binding { phone.testFlight } set: { problem = actions.setTestFlight($0) }) {
                    way("TestFlight", "This Mac sends each version to Apple. You install it on the iPhone.").tag(true)
                    way("This Mac installs it with Xcode", "For developers. It needs the cable or the same Wi-Fi.").tag(false)
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            } else {
                PhoneRow(.notice, "This Mac cannot read how to update the iPhone", "Correct the file phone-delivery.json, or delete it.") {
                    Button("Show in Finder") { actions.showUpdateFile(.delivery) }
                }
            }
        } header: {
            Text("How the iPhone app gets there").textRole(.groupHeader)
        } footer: {
            if phone.readable {
                footer(phone.testFlight ? "Install the app from TestFlight over the one on the iPhone. Do not delete that one first: its keys go with it."
                    : "An app from Xcode stops when its profile ends.")
            }
        }
        .onAppear { actions.readPhone() }
        .sheet(item: $sheets.open) { sheet($0) }
        if phone.readable, phone.testFlight {
            Section {
                PhoneRow(phone.keyID == nil ? .off : .ok, "Upload key", phone.keyID.map { "Added, \($0)" } ?? "Not added") {
                    if phone.keyID == nil {
                        Button("Add upload key…") { sheets.open = .addKey }.buttonStyle(.borderedProminent).tint(Theme.Fill.accent)
                    } else {
                        Button { sheets.open = .removeKey } label: { Text("Remove…").foregroundStyle(Theme.Ink.danger) }
                    }
                }
                PhoneRow(phone.appNumber == nil ? .notice : .ok, "App",
                         phone.appNumber.map { "Apple’s number for it is \($0)" } ?? "Put Apple’s number for it as AGENT_SIGN_APPLE_ID in ~/.config/agent-sign/build.env.") {}
                PhoneRow(signing.level, "Signing", signing.text) {}
            } header: {
                Text("App Store Connect").textRole(.groupHeader)
            }
            Section {
                Toggle(isOn: Binding { phone.sendsAlone } set: { $0 ? (sheets.open = .sendAlone) : turnOff() }) {
                    way("Send without asking", sendText)
                }
                .tint(Theme.Switch.on)
                .disabled(phone.keyID == nil || isBusy)
                if let problem { FieldNote(problem, isError: true) }
            } footer: {
                footer("Agent Sign never submits to the App Store. You do that yourself in App Store Connect.")
            }
        } else if let problem {
            Section { FieldNote(problem, isError: true) }
        }
    }

    private var sendText: String {
        if phone.keyID == nil { return "Add an upload key first." }
        return phone.sendsAlone ? "New versions go to TestFlight by themselves." : "Each upload needs your \(phone.opener)."
    }

    private var signing: (level: StatusMark.Level, text: String) {
        switch phone.signing {
        case nil: return (.checking, "Checking")
        case .ready?: return (.ok, "Ready")
        case .endsSoon(let d)?: return (.notice, "It ends on \(ListTime(now: now(), locale: locale, timeZone: timeZone).shortDay(d)). Renew the certificate or the profile on Apple’s developer site.")
        case .missing?: return (.notice, "A certificate or a profile is missing or ended. Renew it on Apple’s developer site, and install it on this Mac.")
        }
    }

    private func way(_ title: String, _ second: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: title).textRole(.row)
            NameText(second).textRole(.note)
        }
    }

    private func footer(_ text: String) -> some View {
        NameText(text).textRole(.note).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func turnOff() {
        isBusy = true
        Task { @MainActor in
            problem = await actions.setSendsAlone(false)
            isBusy = false
        }
    }

    @ViewBuilder private func sheet(_ s: PhoneSheet) -> some View {
        switch s {
        case .addKey: UploadKeySheet(phone: phone, add: actions.addUploadKey)
        case .sendAlone: SendAloneSheet(turnOn: { await actions.setSendsAlone(true) })
        case .removeKey: RemoveKeySheet(remove: actions.removeUploadKey)
        }
    }
}

/// A row with a mark, and a button at its end.
private struct PhoneRow<Trailing: View>: View {
    private let level: StatusMark.Level
    private let title: String
    private let second: String
    private let trailing: Trailing

    init(_ level: StatusMark.Level, _ title: String, _ second: String, @ViewBuilder trailing: () -> Trailing) {
        (self.level, self.title, self.second, self.trailing) = (level, title, second, trailing())
    }

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            RowLabel(title, second) { StatusMark(level) }
                .accessibilityElement(children: .combine)
            trailing
        }
    }
}

/// The owner reads this before the Mac sends versions alone. Another text needs another number in
/// `PhoneDelivery.consentText`, and then a new yes.
struct SendAloneSheet: View {
    static let texts = [
        "This Mac then sends each release that a trusted key signed to TestFlight, also a fresh copy before 90 days end. If TestFlight on the iPhone also installs with no tap, nobody looks at a new version any more. Leave one of the two off.",
        "A program that runs as you on this Mac could also use the key.",
        "Nothing is ever submitted to the App Store.",
    ]
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?
    @State private var isRunning = false
    let turnOn: @MainActor () async -> String?

    var body: some View {
        DeskSheet("Send new versions without asking?", Self.texts[0]) {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                NameText(Self.texts[1]).textRole(.value)
                NameText(Self.texts[2]).textRole(.value, color: Theme.Ink.secondary)
                if let problem { FieldNote(problem, isError: true) }
            }
            SheetFooter {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(isRunning)
                // Not the default button: Return must not agree to this.
                Button("Turn on") {
                    isRunning = true
                    Task { @MainActor in
                        problem = await turnOn()
                        isRunning = false
                        if problem == nil { dismiss() }
                    }
                }
                .disabled(isRunning)
            }
        }
    }
}

struct RemoveKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?
    let remove: @MainActor () -> String?

    var body: some View {
        DeskSheet("Remove the upload key?", "This Mac can then send no version. Revoke the key in App Store Connect too.") {
            if let problem { FieldNote(problem, isError: true) }
            SheetFooter {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button {
                    problem = remove()
                    if problem == nil { dismiss() }
                } label: {
                    Text("Remove").foregroundStyle(Theme.Ink.danger)
                }
            }
        }
    }
}
#endif
