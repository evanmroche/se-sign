#if DEBUG && targetEnvironment(simulator)
import XCTest

/// Walks through the samples in the running app. For each one: a picture, the check of the buttons, and
/// Apple's accessibility audit. `app/build.sh ui` runs it. GALLERY_ONLY has IDs or the start of IDs,
/// GALLERY_LOOKS is light, dark, or light,dark, GALLERY_SIZE is a text size, and GALLERY_STRICT=1 also
/// fails for a listed state with no sample.
@MainActor
final class GalleryUITests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    /// A finding of the audit that is no fault. It is still printed. Add a line only after a look at the
    /// picture, for as few states and elements as possible.
    private struct Exception {
        let kind: XCUIAccessibilityAuditType
        /// Its description must hold this.
        var says = ""
        /// IDs, or the start of IDs. Empty: every state.
        var states: [String] = []
        /// Only where the button Approve is there and off.
        var approveIsOff = false
        let why: String
        /// Nil: the audit read a text from the picture and names no element.
        let fits: (XCUIElement?, XCUIApplication) -> Bool
    }

    private static func label(_ pattern: String) -> (XCUIElement?, XCUIApplication) -> Bool {
        { e, _ in e?.label.range(of: "^(\(pattern))$", options: .regularExpression) != nil }
    }
    private static let noElement: (XCUIElement?, XCUIApplication) -> Bool = { e, _ in e == nil }
    /// The part of the card that scrolls goes on under its footer, which begins over the time or the result.
    private static let underTheFooter: (XCUIElement?, XCUIApplication) -> Bool = { e, app in
        // Never for the footer itself.
        guard let e, e.label.range(of: "^(Deny|Approve|Try|Close|Open|Check|Read the|[0-9]+ s)", options: .regularExpression) == nil else { return false }
        let first = ["card.timeleft", "card.result"].map { app.descendants(matching: .any)[$0] }.first { $0.exists }
        // The space over the footer, and the fade over that: Theme.Size.scrollFade.
        let gap: CGFloat = 12 + 32
        return first.map { e.frame.maxY > $0.frame.minY - gap && e.frame.minY < app.frame.maxY && e.identifier != $0.identifier } ?? false
    }
    private static let cards = ["card.", "phase.", "refused.", "fit.", "stress.", "demo."]
    private static let alerts = ["detail.banners.change", "detail.relay.remove__", "detail.settings.removeall"]

    private static let exceptions: [Exception] = [
        .init(kind: .all, states: ["selftest.", "icons.all"], why: "It tests the tools. No person sees it.") { _, _ in true },
        .init(kind: .all, why: "The mark of the gallery is not in the app.") { e, _ in e?.identifier == "gallery.state" },

        // Dynamic Type. The pictures with the size accessibility5 show each screen in the largest text.
        .init(kind: .dynamicType, says: "partially", why: "iOS stops the text of its bars at a size.") { e, app in
            guard let e, e.elementType == .button || e.elementType == .staticText else { return false }
            return app.navigationBars.descendants(matching: .any).matching(NSPredicate(format: "label == %@", e.label)).firstMatch.exists
        },
        .init(kind: .dynamicType, says: "partially", states: cards,
              why: "Theme.TextLimit: the header, the time, the pinned line and the band stop growing, so that Deny and Approve stay on the screen.",
              fits: label("SSH login|SSH access|Git commit|Git tag|Request|build.vm|mac.mini|Demo|DEMO|Nothing here is real|[0-9]+ s left|[0-9]+ warnings|Closing does not deny.*")),
        .init(kind: .dynamicType, says: "partially",
              why: "The text over it grows and pushes it off the screen, so the audit cannot follow it to the last size.") { e, app in
            guard let e else { return false }
            return e.frame.minY > app.frame.height / 4
        },
        .init(kind: .dynamicType, says: "partially", states: ["detail.about", "detail.settings", "detail.version", "detail.banners.change", "detail.relay.remove__"],
              why: "The same, for a text that the audit read from the picture.", fits: noElement),

        // Contrast. ContrastTests measures every color of the app on every surface that it stands on.
        .init(kind: .contrast, why: "A button that is off. WCAG 1.4.3 leaves it out, and a line beside it says what is missing.") { e, _ in
            guard let e else { return false }
            return e.elementType == .button && !e.isEnabled
        },
        .init(kind: .contrast, approveIsOff: true, why: "The same: the text inside of Approve.") { e, _ in e.map { $0.label.hasPrefix("Approve ") } ?? true },
        .init(kind: .contrast, why: "The switch of a warning. Its text has 13 to 1. The audit takes the gray track, which has 3.9 to 1, and a control needs 3.") { e, _ in
            e?.identifier.hasPrefix("card.switch.") == true
        },
        .init(kind: .textClipped, states: ["card.files.long", "card.files.hostile"],
              why: "A path takes as many lines as it needs. Looked at on the iPhone 17 at large, xxxLarge and accessibility5: each one is whole.", fits: noElement),
        .init(kind: .contrast, states: ["demo.card.unknown"], why: "The same: Try Approve.", fits: noElement),
        .init(kind: .contrast, states: ["card.agent.", "card.login.", "card.git.", "card.files.", "stress.", "fit."],
              why: "The footer of the card covers it. A person scrolls to it.", fits: underTheFooter),
        .init(kind: .contrast, states: ["card.files.long.open"], why: "The same: the last line of the list stands in the fade over the buttons.", fits: noElement),
        .init(kind: .contrast, states: ["card.sheet"], why: "The home screen under the sheet. Nobody can read it there.", fits: label("Waiting|Relays|Keys|Git commit")),
        .init(kind: .contrast, states: ["detail.about", "detail.key.end"], why: "Dark text on white. The row begins at the soft edge of the bar of iOS.") { e, _ in
            e.map { $0.frame.minY < 130 } ?? false
        },
        .init(kind: .contrast, states: ["detail.version.testflight.required"], why: "Black on white, in a gray ring. The audit takes the ring for the text.", fits: label("2")),
        .init(kind: .contrast, states: ["sheet.scan"], why: "The title in the dark bar of iOS: white, 17 to 1 on the picture. The audit takes the color of the light look.",
              fits: label("Scan the code")),
        .init(kind: .contrast, states: ["sheet.newkey"], why: "Primary text on white, over 15 to 1 on the picture. The row begins at the soft edge of the bar of iOS.",
              fits: label("SSH login")),
        .init(kind: .contrast, states: ["card.files.many.open"], why: "Secondary text on white, 6.3 to 1 on the picture. The same word in the other rows passes.",
              fits: label("Changed")),
        .init(kind: .contrast, states: ["detail.about", "detail.key.end", "detail.relay.end"], why: "The page is scrolled, and the bar of iOS fades the row under it.", fits: noElement),
        .init(kind: .contrast, states: ["stress.all"], why: "Primary text on the tint of a danger: over 4.5 to 1 in ContrastTests.") { e, _ in e?.identifier == "card.switch.1" },
        .init(kind: .contrast, says: "nearly passed", states: ["card.access.phone.8h.on", "card.login.unknown.on", "card.login.worst"],
              why: "The white knob on the blue track of a switch that is on. It needs 3 to 1, and the audit wants the value for text.", fits: noElement),
        .init(kind: .contrast, says: "nearly passed", states: ["card.agent.details"], why: "Secondary text on the page of the card: over 4.5 to 1 in ContrastTests.",
              fits: label("coding agent|terminal")),

        .init(kind: .textClipped, states: ["banner.", "demo.banner__"], why: "A drawing of a banner. iOS draws the real one, and cuts it as here.") { e, _ in e != nil },
        .init(kind: .textClipped, states: ["sheet.paste", "sheet.trust."], why: "A field of one line. Its text scrolls.") { e, _ in e?.elementType == .textField },

        .init(kind: .elementDetection, states: alerts, why: "The page that shines through an alert of iOS.", fits: noElement),
        .init(kind: .sufficientElementDescription, states: ["stress.tag.lookalike", "card.git.tag__", "phase.approved.tag", "detail.serversetup.relay"],
              why: "The message and the name of a tag, and a command, as they are.", fits: label("Denied\\.|“v1\\.4\\.0”|relay/deploy/build\\.sh")),
    ]

    private func exception(_ issue: XCUIAccessibilityAuditIssue, _ state: SampleState, _ name: String, _ app: XCUIApplication) -> Exception? {
        Self.exceptions.first { x in
            x.kind.contains(issue.auditType) && (x.says.isEmpty || issue.compactDescription.contains(x.says))
                && (!x.approveIsOff || state.approve == .off) && (x.states.isEmpty || x.states.contains(where: name.hasPrefix)) && x.fits(issue.element, app)
        }
    }

    /// Some samples have a text size of their own, for example `home.ax3.waiting`, so no other size changes them.
    private func checks(_ state: SampleState) -> XCUIAccessibilityAuditType {
        state.id != "fit.unread" && state.id.range(of: #"\.ax[1-5]"#, options: .regularExpression) == nil ? .all : XCUIAccessibilityAuditType.all.subtracting(.dynamicType)
    }

    override func setUp() { continueAfterFailure = true }

    // MARK: A slow machine

    /// XCTest reports a failed picture as a fault of the test, and there is no error to catch.
    private var mayMissPicture = false, missedPicture = false

    override func record(_ issue: XCTIssue) {
        if mayMissPicture, issue.compactDescription.contains("Failed to get screenshot") {
            missedPicture = true
            print("no picture, one more try: \(issue.compactDescription)")
        } else {
            super.record(issue)
        }
    }

    /// Nil: a busy machine gave none, three times. The buttons and the audit are still checked.
    private func picture(_ app: XCUIApplication, _ name: String) -> XCUIScreenshot? {
        for _ in 0..<3 {
            (mayMissPicture, missedPicture) = (true, false)
            let shot = app.screenshot()
            mayMissPicture = false
            if !missedPicture { return shot }
        }
        slow.append(name)
        return nil
    }

    /// The findings of the audit. A finding counts when a second audit has it too: on a busy machine, one can
    /// look at a picture that is not complete.
    private func audit(_ app: XCUIApplication, _ state: SampleState, _ name: String) -> [String] {
        // The audit of Xcode 26.6 takes a text of the screen as a format, and "%s" in a command crashes
        // its service, which ends the whole run. `install.git` has the same page without it.
        if app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "%s")).firstMatch.exists {
            print("no audit of \(name): it shows a text with %s")
            return []
        }
        guard let first = findings(app, state, name) else { return [] }
        if first.isEmpty { return [] }
        guard let second = findings(app, state, name) else { return first.map(\.line) }
        let again = Set(second.map(\.key))
        for f in first where !again.contains(f.key) { print("audit, found only once: \(f.line)") }
        return first.filter { again.contains($0.key) }.map(\.line)
    }

    /// Screens with no picture, or whose audit never ended. A few can happen on a busy machine.
    private var slow: [String] = []

    /// Nil: the audit did not end in time, twice.
    private func findings(_ app: XCUIApplication, _ state: SampleState, _ name: String) -> [(key: String, line: String)]? {
        for _ in 0..<2 {
            var found: [(key: String, line: String)] = []
            do {
                try app.performAccessibilityAudit(for: checks(state)) { issue in
                    let e = issue.element
                    let key = "\(name): \(issue.compactDescription) [\(e?.identifier ?? "") \(e?.label ?? "no element")"
                    let line = "\(key) \(e.map { "type \($0.elementType.rawValue) \($0.frame)" } ?? "")] \(issue.detailedDescription)"
                    if let x = self.exception(issue, state, name, app) { print("audit, only reported: \(line) \(x.why)") } else { found.append((key, line)) }
                    return true // Handled: the list has it, and the walk goes on.
                }
                return found
            } catch {
                print("the audit of \(name) did not end: \(error)")
            }
        }
        slow.append(name)
        return nil
    }

    func testEverySample() throws {
        var problems: [String] = [], seen: Set<String> = []
        let wanted = env["GALLERY_ONLY"].flatMap { $0.isEmpty ? nil : $0 } ?? "all"
        let app = try walk(wanted, looks: env["GALLERY_LOOKS"] ?? "light") { app, state, name in
            seen.insert(state.id)
            if let taken = picture(app, name) {
                let shot = XCTAttachment(screenshot: taken)
                shot.name = name
                shot.lifetime = .keepAlways
                add(shot)
            }
            problems += Self.buttonProblems(app, state).map { "\(name): \($0)" }
            problems += audit(app, state, name)
        }
        app.terminate()
        if slow.count > 2 { problems.append("no picture or no audit of \(slow.joined(separator: ", "))") }
        XCTAssertFalse(seen.isEmpty, "no sample matches \(wanted)")
        if env["GALLERY_STRICT"] == "1" {
            problems += SampleState.matching(wanted == "all" ? "" : wanted, mac: false).filter { !seen.contains($0.id) }.map { "\($0.id): no sample" }
        }
        let list = XCTAttachment(string: problems.joined(separator: "\n"))
        list.name = "problems"
        list.lifetime = .keepAlways
        add(list)
        XCTAssert(problems.isEmpty, "\(problems.count) problems:\n\(problems.joined(separator: "\n"))")
    }

    /// The check must fail on a refused card that shows Approve. If it does not, no result here counts.
    func testTheCheckFindsABadRefusal() throws {
        var problems: [String] = []
        let app = try walk(SampleState.badRefusal, looks: "light") { app, state, _ in problems += Self.buttonProblems(app, state) }
        app.terminate()
        // Strict: the test fails when the assertion in it passes.
        XCTExpectFailure("the sample is wrong on purpose") { XCTAssertEqual(problems, []) }
        XCTAssertEqual(problems, ["shows Approve, and must not"])
    }

    private func walk(_ wanted: String, looks: String, _ visit: (XCUIApplication, SampleState, String) throws -> Void) throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-gallery", wanted, "-gallery-look", looks, "-gallery-sheets", "full", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if let size = env["GALLERY_SIZE"], !size.isEmpty { app.launchArguments += ["-gallery-size", size] }
        app.launch()
        let marker = app.descendants(matching: .any)["gallery.state"]
        XCTAssertTrue(marker.waitForExistence(timeout: 60), "the gallery did not start")
        var last = ""
        while true {
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let now = marker.value as? String ?? ""
                return !now.isEmpty && now != last
            }, object: nil)
            guard XCTWaiter.wait(for: [ready], timeout: 90) == .completed, let name = marker.value as? String else {
                XCTFail("the gallery stopped after '\(last)'")
                return app
            }
            if name == "done" { return app }
            last = name
            let id = name.components(separatedBy: "__")[0]
            let state = try XCTUnwrap(SampleState.all.first { $0.id == id }, id)
            try visit(app, state, name)
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("agent-sign.gallery.next" as CFString), nil, nil, true)
        }
    }

    private static func buttonProblems(_ app: XCUIApplication, _ state: SampleState) -> [String] {
        var buttons: [String: [SampleState.Button]] = [:]
        for id in [SampleState.approveID, SampleState.denyID] {
            buttons[id] = app.descendants(matching: .any).matching(identifier: id).allElementsBoundByIndex.map { .init(frame: $0.frame, enabled: $0.isEnabled) }
        }
        return state.problems(buttons, screen: app.windows.firstMatch.frame, minHeight: 44)
    }
}
#endif
