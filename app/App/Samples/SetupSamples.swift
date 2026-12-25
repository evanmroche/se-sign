#if DEBUG && targetEnvironment(simulator)
import AgentSignCore
import SwiftUI

/// The first start, and the sheets that pair a relay.
final class SetupSamples: SampleSet {
    private typealias H = SampleHome
    private static let link = try! PairingLink(H.pairingLink)

    private static func setup(_ change: @escaping (inout HomeSnapshot) -> Void) -> HomeSnapshot {
        H.home {
            $0.setupState = SetupState(isOpen: true)
            $0.relays = []
            change(&$0)
        }
    }

    private func step1(_ id: String, _ keyStep: SetupPage.KeyStep) -> Sample {
        page(id, keyStep: keyStep) { $0.keys = PhoneKeys() }
    }

    private func page(_ id: String, keyStep: SetupPage.KeyStep = .ready, _ change: @escaping (inout HomeSnapshot) -> Void) -> Sample {
        Sample(id) {
            let home = Self.setup(change)
            NavigationStack { SetupPage(setup: home.setup!, relays: home.relays, keyStep: keyStep, hasDemo: true) }.tint(Theme.Ink.link)
        }
    }

    /// A sheet over the step that it belongs to.
    private func sheet<V: View>(_ id: String, _ relays: [RelayState] = [], noKeys: Bool = false, @ViewBuilder _ content: @escaping () -> V) -> Sample {
        Sample(id) {
            let home = Self.setup {
                $0.relays = relays
                if noKeys { ($0.keys, $0.setupState.skipped) = (PhoneKeys(), [.keys]) }
            }
            NavigationStack { SetupPage(setup: home.setup!, relays: home.relays, hasDemo: true) }.sheet(isPresented: .constant(true)) { content().tint(Theme.Ink.link) }
        }
    }

    private func pair(_ id: String, _ trouble: PairTrouble? = nil, _ text: String = "", needsKeys: Bool = false, isRunning: Bool = false,
                      size: DynamicTypeSize? = nil) -> Sample {
        sheet(id, noKeys: needsKeys) {
            let page = FitSheet("Pair a relay") {
                PairForm(relay: Self.link.name, address: PairProblem.address(Self.link.url), device: "iPhone", words: .iPhone, needsKeys: needsKeys,
                         error: trouble.map { PairError($0, text) }, isRunning: isRunning, pair: { _ in nil }, showRelay: { _ in }, close: {})
            }
            if let size { page.dynamicTypeSize(size) } else { page }
        }
    }

    private func paste(_ id: String, _ text: String = "") -> Sample {
        sheet(id) { FitSheet("Pairing link") { PasteForm(text: text, use: { _ in }, cancel: {}) } }
    }

    private static let line = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTY= iphone"
    private static func keys(_ done: Set<String> = []) -> [KeyInstall] {
        PhoneKey.defaults.map { KeyInstall($0, line: line.replacingOccurrences(of: " iphone", with: " " + $0.comment), relay: "build-vm", isDone: done.contains($0.raw)) }
    }

    private func done(_ id: String, _ installed: Set<String>, isConnected: Bool = true) -> Sample {
        Sample(id) { NavigationStack { SetupDonePage(relay: "build-vm", isConnected: isConnected, keys: Self.keys(installed), done: {}) } }
    }

    private func install(_ id: String, _ i: Int) -> Sample {
        Sample(id) { NavigationStack { InstallKeyPage(install: Self.keys()[i]) { _ in } } }
    }

    private func paired(_ id: String, _ relay: String, _ hasKeys: Bool) -> Sample {
        Sample(id) {
            NavigationStack { HomePage(home: H.home { $0.keysToInstall = hasKeys ? PhoneKey.defaults.map(\.raw) : [] }) }
                .sheet(isPresented: .constant(true)) { FitSheet { PairedPage(relay: relay, isConnected: !hasKeys, connect: {}, done: {}) }.tint(Theme.Ink.link) }
        }
    }

    override var samples: [Sample] {
        let asked = H.relay { $0.banners = .notAsked }
        return [
            step1("setup.step1", .ready), step1("setup.step1.working", .making),
            step1("setup.step1.failed", .failed(CardText.Keys.notMade("The keychain did not make the key."))),
            step1("setup.step1.nopasscode", .blocked(Biometry.obstacle(.passcodeNotSet)!)),
            step1("setup.step1.nofaceid", .blocked(Biometry.obstacle(.biometryNotEnrolled)!)),
            page("setup.step2") { _ in },
            page("setup.step3") { $0.relays = [asked] },
            page("setup.step3.denied") {
                $0.relays = [H.relay()]
                $0.notices = NoticeSettings(.denied)
            },
            page("setup.agent") { $0.relays = [H.relay { $0.hasAsked = false }] },
            done("setup.done", []), done("setup.done.agent", [], isConnected: false), done("setup.done.part", ["login"]), done("setup.done.all", ["login", "git"]),
            Sample("install.keys") { NavigationStack { InstallKeysPage(keys: Self.keys(["login"])) } },
            install("install.login", 0), install("install.git", 1), install("install.access", 2),
            paired("setup.done.later", "mac-mini", false), paired("setup.paired.first", "build-vm", true),
            pair("sheet.pair"), pair("sheet.pair.working", isRunning: true), pair("pair.nokeys", needsKeys: true, isRunning: true),
            pair("pair.devicetaken", .deviceTaken), pair("pair.devicetaken.ax3", .deviceTaken, size: .accessibility3),
            pair("pair.nametaken", .nameTaken(relay: "build-vm", rk: "")), pair("pair.oldlink", .oldLink), pair("pair.offline", .notReached),
            pair("pair.identity", .wrongRelay), pair("pair.notconfirmed", .notConfirmed), pair("pair.full", .full), pair("pair.keyheld", .keyHeld("login")), pair("pair.cannotsave", .cannotSave),
            paste("sheet.paste"), paste("sheet.paste.bad", "https://example.com/ticket/4711"),
            paste("sheet.paste.new", H.pairingLink.replacingOccurrences(of: "v=1", with: "v=2")),
            paste("sheet.paste.damaged", String(H.pairingLink.dropLast(12))),
            sheet("sheet.banners.direct", [asked]) { FitSheet { PushPathPage(relay: "build-vm", offer: .direct) { _ in } } },
            sheet("sheet.banners.none", [H.relay { $0.banners = .notPossible }]) { FitSheet { PushPathPage(relay: "build-vm", offer: .notPossible) { _ in } } },
            sheet("sheet.banners.direct.ax3", [asked]) { FitSheet { PushPathPage(relay: "build-vm", offer: .direct) { _ in } }.dynamicTypeSize(.accessibility3) },
            sheet("sheet.scan") { Self.scan() },
            sheet("sheet.scan.bad") { Self.scan(problem: "This is not an Agent Sign pairing code.") },
            sheet("sheet.scan.denied") { Self.scan(isDenied: true) },
        ]
    }

    /// The camera is a plain dark area.
    private static func scan(isDenied: Bool = false, problem: String? = nil) -> some View {
        ScanPage(isDenied: isDenied, problem: problem, camera: { EmptyView() }, openSettings: {}, paste: {}, cancel: {})
    }
}
#endif
