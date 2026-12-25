#if DEBUG && targetEnvironment(simulator)
import XCTest

/// Walks through the samples in the running app. For each one: a picture, the check of the buttons, and
/// Apple's accessibility audit. `app/build.sh ui` runs it. GALLERY_ONLY has IDs or the start of IDs,
/// GALLERY_LOOKS is light, dark, or light,dark, GALLERY_SIZE is a text size, and GALLERY_STRICT=1 also
/// fails for a listed state with no sample.
@MainActor
final class GalleryUITests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    /// Only reported: the screens that test this tool, a contrast that Apple calls "nearly passed", and
    /// text that stops growing at some size, as the bars of iOS and the buttons of the card do on purpose.
    /// ContrastTests measures the contrast of every color of the app.
    private func onlyReported(_ issue: XCUIAccessibilityAuditIssue, _ state: SampleState) -> Bool {
        state.id.hasPrefix("selftest.") || issue.element?.identifier == "gallery.state" || ["nearly passed", "partially unsupported"].contains(where: issue.compactDescription.contains)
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
            try app.performAccessibilityAudit { issue in
                let line = "\(name): \(issue.compactDescription) [\(issue.element?.identifier ?? "") \(issue.element?.label ?? "no element")]"
                if self.onlyReported(issue, state) { print("audit, only reported: \(line)") } else { problems.append(line) }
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
        app.launchArguments = ["-gallery", wanted, "-gallery-look", looks, "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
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
