#if os(macOS) && DEBUG
import AgentSignCore
import AppKit
import SwiftUI

/// Pictures of the samples, for the people and the scripts that check the screens. It reads no relay, no
/// key, and no file of the desk. A release build does not have it.
///   agent-sign-desk shots <dir> [ids] [--look light,dark] [--contrast] [--strict] [--size 680x440]
///       writes <id>__<look>.png and .json. `ids`: IDs or the start of IDs, with commas between them.
///       --strict also fails for a listed state that has no sample. --size: of the main window.
///   agent-sign-desk motion <dir> [ids] [--look light,dark] [--less]
///       records each change of a screen, frame by frame. --less: with Reduce Motion
///   agent-sign-desk gallery <id> [--look dark]   shows one sample on the screen until it is closed
///   agent-sign-desk gallery <id> --live          runs the real approval panel on that request, beside a
///       window of another kind, and prints each answer. `ids`: DeskLiveCard.ids
///   agent-sign-desk gallery                      lists the samples
public enum DeskGallery {
    public static let commands = ["shots", "motion", "gallery"]

    @MainActor
    public static func run(_ args: [String]) -> Never {
        Sample.fixProcess()
        var plain: [String] = [], looks = ["light", "dark"], contrast = false, strict = false, live = false, less = false
        var rest = args.dropFirst().makeIterator()
        while let a = rest.next() {
            switch a {
            case "--look": looks = (rest.next() ?? "").split(separator: ",").map(String.init)
            case "--contrast": contrast = true
            case "--strict": strict = true
            case "--live": live = true
            case "--less": less = true
            case "--size":
                let s = (rest.next() ?? "").split(separator: "x").compactMap { Double($0) }
                guard s.count == 2 else { fail("--size takes <width>x<height>") }
                WindowShot.size = NSSize(width: s[0], height: s[1])
            default: plain.append(a)
            }
        }
        guard !looks.isEmpty, looks.allSatisfy({ ["light", "dark"].contains($0) }) else { fail("--look takes light, dark, or light,dark") }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if args.first == "gallery" {
            guard let id = plain.first else {
                SampleRegistry.all.forEach { print($0.id) }
                exit(0)
            }
            if live { showLive(id) }
            guard let sample = SampleRegistry.all.first(where: { $0.id == id }) else { fail("no sample \(id)") }
            show(sample, dark: looks == ["dark"], contrast: contrast)
        }
        WindowShot.prepareProcess()
        guard let dir = plain.first, plain.count <= 2 else { fail("usage: agent-sign-desk shots <dir> [ids] [--look light,dark] [--contrast] [--strict]") }
        let wanted = plain.count == 2 ? plain[1] : ""
        if args.first == "motion" {
            Task { @MainActor in
                do {
                    let bad = try await MotionRecorder.record(URL(fileURLWithPath: dir), wanted, looks, less: less)
                    for line in bad { FileHandle.standardError.write(Data("PROBLEM \(line)\n".utf8)) }
                    exit(bad.isEmpty ? 0 : 1)
                } catch { fail("\(error)") }
            }
            app.run()
            exit(1)
        }
        Task { @MainActor in
            exit(await shots(URL(fileURLWithPath: dir), wanted, looks, contrast: contrast, strict: strict))
        }
        app.run()
        exit(1)
    }

    @MainActor
    private static func shots(_ dir: URL, _ wanted: String, _ looks: [String], contrast: Bool, strict: Bool) async -> Int32 {
        var bad = SampleRegistry.problems
        let samples = SampleRegistry.matching(wanted, mac: true)
        if strict { bad += SampleRegistry.missing(wanted, mac: true).map { "\($0): no sample" } }
        if samples.isEmpty { bad.append("no sample matches '\(wanted)'") }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for (state, sample) in samples {
                for look in looks {
                    let shot = WindowShot(sample, dark: look == "dark", contrast: contrast)
                    let (picture, note) = await shot.picture()
                    let size = shot.window.frame
                    let (buttons, ellipses, spoken, nameless) = shot.elements()
                    let problems = state.problems(buttons, screen: size, minHeight: Theme.Size.hitArea)
                        // The screens that test this tool have bare fields.
                        + (state.id.hasPrefix("selftest.") ? [] : nameless)
                    shot.close()
                    let name = "\(state.id)__\(look)\(contrast ? "-contrast" : "")"
                    try picture.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name + ".png"))
                    var report = SampleReport(id: state.id, name: name, problems: problems, notes: note.map { [$0] } ?? [], ends: sample.ends, ellipses: ellipses)
                    report.spoken = spoken
                    try report.json.write(to: dir.appendingPathComponent(name + ".json"))
                    print("\(name)  \(Int(size.width))x\(Int(size.height))")
                    bad += problems.map { "\(name): \($0)" }
                }
            }
        } catch { bad.append("\(error)") }
        for line in bad { FileHandle.standardError.write(Data("PROBLEM \(line)\n".utf8)) }
        return bad.isEmpty ? 0 : 1
    }

    @MainActor
    private static func show(_ sample: Sample, dark: Bool, contrast: Bool) -> Never {
        let shot = WindowShot(sample, dark: dark, contrast: contrast)
        shot.window.center()
        NSApp.activate(ignoringOtherApps: true)
        shot.window.makeKeyAndOrderFront(nil)
        let closed = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: shot.window, queue: .main) { _ in exit(0) }
        withExtendedLifetime((shot, closed)) { NSApp.run() }
        exit(0)
    }

    /// The window with a text field stands for the app that the owner types in.
    @MainActor
    private static func showLive(_ id: String) -> Never {
        let other = NSWindow(contentRect: NSRect(x: 40, y: 80, width: 340, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        other.title = "Another app"
        let field = NSTextField(frame: NSRect(x: 20, y: 40, width: 300, height: 24))
        field.setAccessibilityIdentifier("other.field")
        other.contentView?.addSubview(field)
        other.makeKeyAndOrderFront(nil)
        other.makeFirstResponder(field)
        NSApp.activate(ignoringOtherApps: true)
        setvbuf(stdout, nil, _IOLBF, 0)
        guard DeskLiveCard.show(id, seconds: 60, say: { print($0) }) else { fail("no live card \(id). There are: \(DeskLiveCard.ids.joined(separator: ", "))") }
        withExtendedLifetime(other) { NSApp.run() }
        exit(0)
    }

    private static func fail(_ s: String) -> Never {
        FileHandle.standardError.write(Data("agent-sign-desk: \(s)\n".utf8))
        exit(2)
    }
}
#endif
