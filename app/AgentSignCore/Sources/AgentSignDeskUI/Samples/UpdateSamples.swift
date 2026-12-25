#if os(macOS) && DEBUG
import AgentSignCore
import SwiftUI

/// Invented parts for the page Updates: two relays, this Mac, and an iPhone, and a release that this Mac checked.
extension FleetSnapshot {
    static let sampleCommit = "9f31c0a7d2b84e6f1a0c55d3e7b2904c8f6a1d02", sampleOld = "4b7de19c03fa5682e1d9c4b07a36f58e2c915d70"

    /// Every part is on 1.4.0, or with `behind` on 1.3.2.
    static func sample(behind: Bool = false, automatic: Bool = true) -> FleetSnapshot {
        let now = Sample.now
        func part(_ id: String, _ name: String, _ kind: PartSnapshot.Kind) -> PartSnapshot {
            var p = PartSnapshot(id: id, name: name, kind: kind, version: behind ? "1.3.2+\(sampleOld)" : "1.4.0+\(sampleCommit)", state: behind ? .needsYou : .current,
                                 phase: behind ? .behind : .current, updated: now - (behind ? 30 * 86_400 : 540))
            if kind == .relay || kind == .macRelay { p.lastAnswer = now - 60 }
            return p
        }
        return FleetSnapshot(release: behind ? .available : .current, target: .init(commit: sampleCommit, release: "1.4.0"), version: behind ? "1.3.2" : "1.4.0", checkedAt: now - 660,
                             automatic: automatic, parts: [part("rk1", "build-vm", .relay), part("rk2", "mac-mini", .macRelay), part("desk", "Agent Sign Desk", .mac), part("iphone", "iPhone", .phone)],
                             started: automatic, checked: true)
    }

    enum SamplePart: Int { case relay, macRelay, mac, phone }

    /// One part on the old version in a state of its own. The parts before it are done, and `others` waits.
    static func sample(_ i: SamplePart, _ state: PartSnapshot.State, _ phase: PartPhase, step: PartStep? = nil, testFlight: Bool = false,
                       _ change: (inout PartSnapshot) -> Void = { _ in }) -> FleetSnapshot {
        var f = sample()
        f.release = i == .phone ? .current : .available
        f.phone = PhoneWay(testFlight: testFlight, keyID: testFlight ? "4K7Q2MX9RT" : nil, appNumber: "1234567890", signing: .ready)
        var p = f.parts[i.rawValue]
        (p.version, p.state, p.phase, p.step, p.updated) = ("1.3.2+\(sampleOld)", state, phase, step, nil)
        if state == .updating { p.started = Sample.now - 540 }
        change(&p)
        f.parts[i.rawValue] = p
        return f
    }
}

final class UpdateSamples: SampleSet {
    private typealias Fleet = FleetSnapshot
    private static let now = Sample.now
    /// "Tries again at 10:05".
    private static let later = now + 24 * 60

    override var samples: [Sample] { release + update + relays + mac + phone + testFlight + extremes + places }

    // MARK: The line

    private var release: [Sample] {
        func line(_ id: String, behind: Bool = false, ends: [String] = [], _ change: (inout Fleet) -> Void) -> Sample {
            var f = Fleet.sample(behind: behind)
            change(&f)
            return page(id, f, ends: ends)
        }
        return [
            line("update.unchecked") { $0 = FleetSnapshot(version: "1.4.0", parts: $0.parts.map { p in var p = p; (p.state, p.phase) = (.waiting, .noRelease); return p }) },
            line("update.checking") { $0.release = .checking },
            line("update.current", ends: ["up to date (1.4.0)"]) { _ in },
            line("update.notarelease", ends: ["up to date (1.4.0)"]) { $0.release = .notARelease },
            line("update.finish", ends: ["source folder:"]) { $0.notes = [.startFile] },
            line("update.mismatch", ends: ["source folder:"]) { $0.notes = [.mismatch] },
            line("update.signers", ends: ["this Mac trusts."]) { $0.notes = [.signers] },
            line("update.checkfailed", ends: ["tries again at"]) { $0.release = .checkFailed(next: Self.now + 6 * 3600 - 60) },
            line("update.refused", ends: ["install it by hand."]) { $0.release = .refused },
            line("update.rewritten", ends: ["install it by hand."]) { $0.release = .rewritten },
            line("update.unavailable", ends: ["source folder:"]) { f in
                (f.release, f.automatic, f.started, f.target) = (.unavailable, false, false, nil)
                for i in f.parts.indices { (f.parts[i].state, f.parts[i].phase) = (.waiting, .noRelease) }
            },
            line("update.nosigners", ends: ["source folder:"]) { $0.release = .noSigners; $0.automatic = false },
            line("update.stopped", behind: true, ends: ["to its network."]) { f in
                f.release = .stopped
                for i in 0..<4 { (f.parts[i].state, f.parts[i].phase) = (.waiting, i < 2 ? .away : .noRelay) }
            },
            line("update.profile", ends: ["installs a fresh copy."]) { f in
                (f.parts[3].phase, f.parts[3].ends) = (.expires, Self.now + 12 * 86_400)
            },
        ]
    }

    private var update: [Sample] {
        var ready = Fleet.sample(behind: true), one = Fleet.sample(automatic: false), waiting = Self.running, done = Fleet.sample()
        (ready.automatic, ready.started, ready.hasPrepared) = (false, false, true)
        one.parts[0] = Fleet.sample(behind: true).parts[0]
        waiting.parts[1] = Fleet.sample().parts[1]
        (waiting.parts[2].state, waiting.parts[2].phase) = (.waiting, .request)
        (done.doneAt, done.doneParts, done.parts[3].version, done.parts[3].phase) = (Self.now - 540, 3, "1.3.2+\(Fleet.sampleOld)", .unchanged)
        done.parts[3].updated = Self.now - 30 * 86_400
        var early = ready
        (early.hasPrepared, early.isPreparing) = (false, true)
        return [
            page("update.available", ready, ends: ["Ready to install"]), page("update.preparing", early, ends: ["Gets ready to install"]),
            page("update.behind", one, ends: ["newest release is 1.4.0."]), page("update.running", Self.running, ends: ["1 of 4 done"]),
            page("update.waiting", waiting, ends: ["for your answer."]), page("update.done", done, ends: ["9:32"]),
            page("update.doneleft", Self.left, ends: ["connect or unlock it."]),
            page("update.part.current", Fleet.sample(), open: "rk1"),
            page("update.part.unchanged", done, open: "iphone", ends: ["changed nothing here."]), page("update.part.behind", one, open: "rk1"),
            page("update.part.queued", Self.running, open: "desk", ends: ["Waits for this Mac"]),
            page("update.part.norelease", Self.each(.waiting, .noRelease) { $0.target = nil; $0.release = .unchecked }, open: "rk1", ends: ["Click Check now."]),
            page("update.part.unchecked", Self.each(.waiting, .unchecked) { $0.release = .checkFailed(next: Self.later) }, open: "desk"),
            page("update.part.norelay", Self.each(.waiting, .noRelay) { $0.release = .stopped; $0.parts[0].phase = .away; $0.parts[1].phase = .away }, open: "desk"),
            part("update.part.noversion", .macRelay, .needsYou, .unknown, ends: ["click Replace."]) { $0.version = "" },
            part("update.part.interrupted", .relay, .failed, .interrupted, ends: ["Tries again at"]) { $0.nextTry = Self.later },
            part("update.part.dev", .phone, .needsYou, .ownBuild, ends: ["click Replace."]) { $0.version = "1.3.2+dev" },
            page("update.part.other", { var f = Fleet.sample(); f.otherDevices = [.init(name: "mac-studio", isMac: true, version: f.parts[0].version), .init(name: "work-iphone", isMac: false, version: "1.3.2+\(Fleet.sampleOld)")]; return f }(),
                 ends: ["from another Mac"]),
        ]
    }

    private static let running: Fleet = {
        var f = Fleet.sample(.macRelay, .updating, .building, step: .init(2, of: 4))
        let old = Fleet.sample(behind: true)
        for i in [2, 3] {
            f.parts[i] = old.parts[i]
            (f.parts[i].state, f.parts[i].phase) = (.waiting, .queued)
        }
        return f
    }()

    private static let left = Fleet.sample(.phone, .waiting, .away)

    private static func each(_ state: PartSnapshot.State, _ phase: PartPhase, _ change: (inout Fleet) -> Void = { _ in }) -> Fleet {
        var f = Fleet.sample(behind: true)
        for i in f.parts.indices { (f.parts[i].state, f.parts[i].phase) = (state, phase) }
        change(&f)
        return f
    }

    // MARK: The parts

    private var relays: [Sample] {
        [
            part("update.part.relay.steps", .relay, .updating, .testing, step: .init(4, of: 4), ends: ["step 4 of 4"]),
            part("update.part.relay.request", .relay, .waiting, .request, ends: ["request to end"]),
            part("update.part.relay.notyet", .relay, .waiting, .notYet, ends: ["Asks again at"]) { $0.nextTry = Self.later },
            part("update.part.relay.away", .relay, .waiting, .away, ends: ["VPN on?"]) { p in
                p.lastAnswer = Self.now - 29 * 60
                p.trouble = "The address did not answer. Is Tailscale or the VPN on?"
            },
            part("update.part.relay.off", .relay, .needsYou, .off, ends: ["has checked."]),
            part("update.part.relay.error", .relay, .needsYou, .error, ends: ["each minute."]) { $0.troubleSince = Self.now - 120 },
            part("update.part.relay.unreadable", .relay, .needsYou, .unreadable, ends: ["Run this on build-vm:"]),
            part("update.part.relay.unpaired", .relay, .needsYou, .error, ends: ["Pair it again."]) { $0.unpaired = true },
            part("update.part.relay.local", .relay, .waiting, .local, ends: ["run this once:"]),
            part("update.part.relay.rolledback", .relay, .failed, .wentBack, ends: ["then click Try again:"]) { $0.stopped = true },
            part("update.part.relay.failed", .relay, .failed, .failed, ends: ["tries again at"]) { $0.nextTry = Self.later },
            part("update.part.relay.timeout", .relay, .failed, .timeout, ends: ["then click Try again:"]),
            part("update.part.relay.nogo", .macRelay, .needsYou, .noGo, ends: ["Run this on this Mac:"]),
            part("update.part.relay.root", .macRelay, .needsYou, .asRoot, ends: ["click Try again:"]),
            part("update.part.relay.notfound", .macRelay, .needsYou, .notFound, ends: ["without sudo:"]),
            part("update.part.relay.notrunning", .macRelay, .needsYou, .away, ends: ["click Try again:"]),
        ]
    }

    private var mac: [Sample] {
        [
            part("update.part.mac.steps", .mac, .updating, .installing, step: .init(3, of: 3), ends: ["Replacing the app"]),
            part("update.part.mac.request", .mac, .waiting, .request, ends: ["request to end"]),
            part("update.part.mac.restarting", .mac, .updating, .restarting, ends: ["comes back."]),
            part("update.part.mac.restart", .mac, .failed, .restart, ends: ["Desk to use it."]),
            part("update.part.mac.failed", .mac, .failed, .failed, ends: ["tries again at"]) { $0.nextTry = Self.later },
            part("update.part.mac.rolledback", .mac, .failed, .wentBack, ends: ["the old version."]) { $0.stopped = true },
        ]
    }

    private var phone: [Sample] {
        func current(_ p: inout PartSnapshot, _ days: Double) { (p.version, p.ends) = ("1.4.0+\(Fleet.sampleCommit)", Self.now + days * 86_400) }
        return [
            part("update.part.phone.steps", .phone, .updating, .installing, step: .init(2, of: 3), ends: ["for a moment."]),
            part("update.part.phone.request", .phone, .waiting, .request),
            part("update.part.phone.away", .phone, .waiting, .away, ends: ["Wi-Fi as this Mac."]),
            part("update.part.phone.locked", .phone, .waiting, .locked, ends: ["app is ready."]),
            part("update.part.phone.battery", .phone, .waiting, .battery, ends: ["below 30%."]),
            part("update.part.phone.trust", .phone, .needsYou, .notTrusted, ends: ["tap Trust."]),
            part("update.part.phone.devmode", .phone, .needsYou, .noDevMode, ends: ["restarts once."]),
            part("update.part.phone.notools", .phone, .needsYou, .noXcode, ends: ["open it once."]),
            part("update.part.phone.noxcodegen", .phone, .needsYou, .noXcodeGen, ends: ["Run this on this Mac:"]),
            part("update.part.phone.nosettings", .phone, .needsYou, .noSettings, ends: ["says how."]),
            part("update.part.phone.nosigning", .phone, .needsYou, .noIdentity, ends: ["Apple account."]),
            part("update.part.phone.notchosen", .phone, .needsYou, .notChosen, ends: ["shows the ID:"]),
            part("update.part.phone.failed", .phone, .failed, .failed, ends: ["click Try again."]),
            part("update.part.phone.profile", .phone, .current, .expires, ends: ["a fresh copy."]) { current(&$0, 12) },
            part("update.part.phone.ended", .phone, .current, .ended, ends: ["Your keys stay."]) { current(&$0, -8) },
            part("update.part.phone.damaged", .phone, .needsYou, .badDelivery, ends: ["app with Xcode."]),
        ]
    }

    private var testFlight: [Sample] {
        func tf(_ id: String, _ state: PartSnapshot.State, _ phase: PartPhase, step: PartStep? = nil, sendsAlone: Bool = false, ends: [String], _ change: @escaping (inout PartSnapshot) -> Void = { _ in }) -> Sample {
            part("update.part.phone.\(id)", .phone, state, phase, step: step, testFlight: true, sendsAlone: sendsAlone, ends: ends) { p in
                p.build = "1234.0"
                change(&p)
            }
        }
        func current(_ p: inout PartSnapshot, _ days: Double) { (p.version, p.ends) = ("1.4.0+\(Fleet.sampleCommit)", Self.now + days * 86_400) }
        return [
            tf("tf.steps", .updating, .appleChecks, step: .init(3, of: 4), ends: ["step 3 of 4"]) { $0.sent = Self.now - 540 },
            tf("tf.ready", .needsYou, .ready, ends: ["request is open."]) { $0.hasCopy = true },
            tf("tf.install", .waiting, .inTestFlight, ends: ["open Agent Sign once."]) { $0.ready = Self.now - 600 },
            tf("tf.late", .waiting, .inTestFlight, ends: ["open Agent Sign once."]) { $0.ready = Self.now - 90_000 },
            tf("tf.slow", .updating, .appleChecks, step: .init(3, of: 4), ends: ["can take hours."]) { $0.sent = Self.now - 10_140 },
            tf("tf.noanswer", .waiting, .noAnswer, ends: ["Tries again at"]) { $0.nextTry = Self.later },
            tf("tf.refused", .needsYou, .refused, ends: ["builds a new copy."]),
            tf("tf.key", .needsYou, .badKey, ends: ["click Try again."]),
            tf("tf.nokey", .needsYou, .noKey, ends: ["no upload key"]),
            tf("tf.keyclosed", .needsYou, .keyClosed, sendsAlone: true, ends: ["again in Settings."]),
            tf("tf.signing", .needsYou, .signing, ends: ["click Try again."]),
            tf("tf.signingsoon", .current, .signing, ends: ["install it on this Mac."]) { current(&$0, 20) },
            tf("tf.agreement", .needsYou, .agreement, ends: ["click Try again."]),
            tf("tf.failed", .failed, .failed, ends: ["tries again at"]) { $0.nextTry = Self.later },
            tf("tf.timeout", .failed, .timeout, ends: ["builds a new copy."]),
            tf("tf.xcode", .needsYou, .noXcode, ends: ["click Try again."]),
            tf("tf.expires", .needsYou, .expires, ends: ["Send a fresh copy."]) { current(&$0, 12); $0.hasCopy = true },
            tf("tf.ended", .needsYou, .ended, ends: ["it to TestFlight."]) { current(&$0, -8) },
            tf("store", .waiting, .appStore, ends: ["in App Store Connect."]),
        ]
    }

    // MARK: Hard cases, and other places

    private var extremes: [Sample] {
        var many = Fleet.sample(behind: true)
        many.release = .current
        many.parts[0].name = "staging-build-runner-03.eu-west.internal.example.com"
        (many.parts[0].phase, many.parts[1].phase, many.parts[3].phase, many.parts[3].state) = (.off, .noGo, .noDevMode, .needsYou)
        many.parts[2] = Fleet.sample().parts[2]
        let raw = "the build of 9f31c0a7d2b84e6f1a0c55d3e7b2904c8f6a1d02 failed: no space left on device"
        let failed = Fleet.sample(.relay, .failed, .failed) { ($0.rawReason, $0.failed, $0.stopped) = (raw, Self.now - 60, true) }
        return [
            page("update.extremes", many, size: Theme.Desk.smallest),
            Sample("update.details", .window(Theme.Desk.window.width, Theme.Desk.window.height), ends: ["can change these."]) {
                Self.window(failed, nil).sheet(isPresented: .constant(true)) {
                    UpdateDetailsSheet(details: UpdateDetails(failed.parts[0], failed, ListTime(now: Self.now, locale: Locale(identifier: "en_US"), timeZone: .gmt)))
                }
            },
        ]
    }

    private var places: [Sample] {
        var done = Fleet.sample(), old = Fleet.sample(behind: true, automatic: false)
        (done.doneAt, done.doneParts) = (Self.now - 540, 3)
        old.newerRelay = "build-vm"
        let off = Fleet.sample(.relay, .needsYou, .off)
        func overview(_ id: String, _ f: Fleet, ends: [String]) -> Sample {
            Sample(id, .window(Theme.Desk.window.width, Theme.Desk.window.height), ends: ends) { Self.window(f, nil, .overview) }
        }
        return [
            overview("desk.update.ready", { var f = old; (f.newerRelay, f.hasPrepared) = (nil, true); return f }(), ends: ["4 parts to update."]),
            overview("desk.update.running", Self.running, ends: ["step 2 of 4"]),
            overview("desk.update.needsyou", off, ends: ["there, once."]),
            overview("desk.update.done", done, ends: ["9:32"]),
            overview("desk.updateself", old, ends: ["until it is updated."]),
        ] + MenuSamples.updates([("menu.updateready", Fleet.sample(behind: true, automatic: false)), ("menu.updating", Self.running), ("menu.updateneeds", off)])
    }

    // MARK: Tools

    private func part(_ id: String, _ i: Fleet.SamplePart, _ state: PartSnapshot.State, _ phase: PartPhase, step: PartStep? = nil, testFlight: Bool = false,
                      sendsAlone: Bool = false, ends: [String] = [], _ change: (inout PartSnapshot) -> Void = { _ in }) -> Sample {
        var f = Fleet.sample(i, state, phase, step: step, testFlight: testFlight, change)
        f.phone.sendsAlone = sendsAlone
        return page(id, f, open: f.parts[i.rawValue].id, ends: ends)
    }

    private func page(_ id: String, _ f: Fleet, open: String? = nil, ends: [String] = [], size: CGSize = Theme.Desk.window) -> Sample {
        Sample(id, .window(size.width, size.height), ends: ends) { Self.window(f, open) }
    }

    private static func window(_ f: Fleet, _ open: String?, _ tab: DeskTab = .updates) -> DeskWindowView {
        var s = DeskSnapshot.sampleReady
        s.relays[1] = .init(name: "mac-mini", url: "https://mac-mini.example.com", rk: "rk2", reachable: true)
        s.fleet = f
        if f.parts.contains(where: { $0.phase == .request }) {
            s.waiting = [.init(id: "r1", relay: "build-vm", act: "Log in to web-01 as deploy", expires: Sample.now.addingTimeInterval(51))]
        }
        return DeskWindowView(model: DeskModel(s), navigation: DeskNavigation(tab, open: Set(open.map { [DeskNavigation.partRow($0)] } ?? [])))
    }
}

/// The page iPhone app of the settings, with its sheets.
final class PhoneSettingsSamples: SampleSet {
    override var samples: [Sample] {
        let ask = PhoneWay(testFlight: true, keyID: "4K7Q2MX9RT", appNumber: "1234567890", signing: .ready)
        var none = ask, alone = ask
        none.keyID = nil
        alone.sendsAlone = true
        func key(_ id: String, _ form: UploadKeyForm, _ file: String, _ problem: UploadKeyForm.Problem?, ends: [String]) -> Sample {
            sheet(id, none, ends: ends) { UploadKeySheet(phone: none, form: form, file: file, problem: problem) { _ in nil } }
        }
        return [
            settings("settings.phone.testflight", ask, ends: ["go with it."]), settings("settings.phone.ask", ask, ends: ["without asking"]),
            settings("settings.phone.nokey", none, ends: ["upload key first."]), settings("settings.phone.xcode", PhoneWay(), ends: ["same Wi-Fi."]),
            settings("settings.phone.auto.on", alone, ends: ["without asking"]),
            key("settings.phone.addkey", .init(pem: "x", keyID: "4K7Q2MX9RT"), "AuthKey_4K7Q2MX9RT.p8", nil, ends: ["key is added."]),
            key("settings.phone.badkey", .init(pem: "x"), "notes.p8", .notAKey, ends: ["App Store Connect key."]),
            key("settings.phone.badid", .init(pem: "x", keyID: "4K7Q2MX9RT", issuer: "4K7Q2MX9RT"), "AuthKey_4K7Q2MX9RT.p8", .issuer, ends: ["the page Integrations."]),
            sheet("settings.phone.auto", ask, ends: ["two off.", "use the key.", "to the App Store."]) { SendAloneSheet { nil } },
            sheet("settings.phone.removekey", ask, ends: ["Connect too."]) { RemoveKeySheet { nil } },
        ]
    }

    private func settings(_ id: String, _ phone: PhoneWay, ends: [String]) -> Sample {
        let page = SettingsSamples.page(phone)
        let height = NSHostingView(rootView: page).fittingSize.height
        return Sample(id, .window(SettingsView.width, height), ends: ends) { page.background(SampleToolbar(tab: .phone)) }
    }

    private func sheet<V: View>(_ id: String, _ phone: PhoneWay, ends: [String], @ViewBuilder _ content: @escaping () -> V) -> Sample {
        let page = SettingsSamples.page(phone)
        let height = NSHostingView(rootView: page).fittingSize.height
        return Sample(id, .window(SettingsView.width, height), ends: ends) {
            page.background(SampleToolbar(tab: .phone)).sheet(isPresented: .constant(true), content: content)
        }
    }
}
#endif
