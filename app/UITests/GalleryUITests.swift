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
        let why: String
        /// Nil: the audit read a text from the picture and names no element.
        let fits: (XCUIElement?, XCUIApplication) -> Bool
    }

    private static func label(_ pattern: String) -> (XCUIElement?, XCUIApplication) -> Bool {
        { e, _ in e?.label.range(of: "^(\(pattern))$", options: .regularExpression) != nil }
    }
    private static let noElement: (XCUIElement?, XCUIApplication) -> Bool = { e, _ in e == nil }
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
        .init(kind: .contrast, states: ["card.arming", "demo.card.unknown"], why: "The same: the text of Approve, which is off here.", fits: noElement),
        .init(kind: .contrast, states: ["card.sheet", "sheet.scan"], why: "The page under a sheet. Nobody can read or reach it, and the audit measures what lies over it.") { e, _ in
            guard let e else { return false }
            return !e.isHittable
        },
        .init(kind: .contrast, states: ["card.sheet.small"], why: "The title of the page under the sheet, dimmed by iOS.", fits: noElement),
        .init(kind: .contrast, states: ["detail.about", "detail.key.end", "detail.relay.end"], why: "The page is scrolled, and the bar of iOS fades the row under it.", fits: noElement),
        .init(kind: .contrast, states: ["stress.all"], why: "Primary text on the tint of a danger: over 4.5 to 1 in ContrastTests.") { e, _ in e?.identifier == "card.switch.1" },
        .init(kind: .contrast, says: "nearly passed", states: ["card.access.phone.8h.on", "card.login.unknown.on", "card.login.worst"],
              why: "The white knob on the blue track of a switch that is on. It needs 3 to 1, and the audit wants the value for text.", fits: noElement),
        .init(kind: .contrast, says: "nearly passed", states: ["card.agent.details"], why: "Secondary text on the page of the card: over 4.5 to 1 in ContrastTests.",
              fits: label("coding agent|terminal")),

        .init(kind: .elementDetection, states: alerts, why: "The page that shines through an alert of iOS.", fits: noElement),
        .init(kind: .sufficientElementDescription, states: ["stress.tag.lookalike", "detail.serversetup.relay"], why: "The message of the tag, and a command, as they are.",
              fits: label("Denied\\.|relay/deploy/build\\.sh")),
    ]

    private func exception(_ issue: XCUIAccessibilityAuditIssue, _ name: String, _ app: XCUIApplication) -> Exception? {
        Self.exceptions.first { x in
            x.kind.contains(issue.auditType) && (x.says.isEmpty || issue.compactDescription.contains(x.says))
                && (x.states.isEmpty || x.states.contains(where: name.hasPrefix)) && x.fits(issue.element, app)
        }
    }

    /// Some samples have a text size of their own, for example `home.ax3.waiting`, so no other size changes them.
    private func checks(_ state: SampleState) -> XCUIAccessibilityAuditType {
        state.id.range(of: #"\.ax[1-5]"#, options: .regularExpression) == nil ? .all : XCUIAccessibilityAuditType.all.subtracting(.dynamicType)
    }

    override func setUp() { continueAfterFailure = true }

    func testEverySample() throws {
        var problems: [String] = [], seen: Set<String> = []
        let wanted = env["GALLERY_ONLY"].flatMap { $0.isEmpty ? nil : $0 } ?? "all"
        let app = try walk(wanted, looks: env["GALLERY_LOOKS"] ?? "light") { app, state, name in
            seen.insert(state.id)
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
            problems += Self.buttonProblems(app, state).map { "\(name): \($0)" }
            try app.performAccessibilityAudit(for: checks(state)) { issue in
                let e = issue.element
                let line = "\(name): \(issue.compactDescription) [\(e?.identifier ?? "") \(e?.label ?? "no element") \(e.map { "type \($0.elementType.rawValue) \($0.frame)" } ?? "")] \(issue.detailedDescription)"
                if let x = self.exception(issue, name, app) { print("audit, only reported: \(line) \(x.why)") } else { problems.append(line) }
                return true // Handled: the list has it, and the walk goes on.
            }
        }
        app.terminate()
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
            guard XCTWaiter.wait(for: [ready], timeout: 30) == .completed, let name = marker.value as? String else {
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
