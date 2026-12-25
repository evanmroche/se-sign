#if os(macOS) && DEBUG
import AgentSignCore
import SwiftUI

/// The changes in the main window. A click goes through the control on the page.
final class WindowMotions: SampleSet {
    override var motions: [Motion] {
        func window(_ id: String, _ tab: DeskTab, open: Set<String> = [], settings: [String: Bool] = [:], seconds: TimeInterval = 0.6, _ first: DeskSnapshot = .samplePages,
                    _ play: @escaping @MainActor (DeskModel, MotionRun) -> Void) -> Motion {
            Motion(id, size: Theme.Desk.window, settings: settings, seconds: seconds) { run in
                let model = DeskModel(first)
                let _ = run.play = { play(model, run) }
                DeskWindowView(model: model, navigation: DeskNavigation(tab, open: open))
            }
        }
        var noKeys = DeskSnapshot.samplePages
        (noKeys.keys, noKeys.relays, noKeys.history, noKeys.hosts, noKeys.yubiKey) = ([], [], [], [], .init())
        let updating = FleetSnapshot.sample(.macRelay, .updating, .building, step: PartStep(2, of: 4))
        var pages = DeskSnapshot.samplePages
        pages.fleet = updating
        return [
            window("motion.step", .overview, settings: [DeskSettings.setupKey: true], noKeys) { model, _ in
                model.set(\.keys, DeskSnapshot.samplePages.keys.filter(\.isEnclave))
            },
            window("motion.parts", .updates, seconds: 1, pages) { model, run in
                model.set(\.fleet, .sample(.macRelay, .updating, .building, step: PartStep(3, of: 4)))
                run.after(0.5) { model.set(\.fleet, .sample(.mac, .updating, .building, step: PartStep(1, of: 4))) }
            },
            window("motion.row", .keys, seconds: 1) { _, run in
                run.press("Git signing key")
                run.after(0.5) { run.press("Git signing key") }
            },
            window("motion.copy", .relays, open: [DeskNavigation.relayRow(pages.relays[0].rk)], seconds: 1.9) { _, run in run.press("Copy Address") },
        ]
    }
}
#endif
