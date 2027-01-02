#if DEBUG && targetEnvironment(simulator)
import XCTest

/// Walks through the samples in the running app. For each one: a picture, the check of the buttons, and
/// Apple's accessibility audit. `app/build.sh ui` runs it. GALLERY_ONLY has IDs or the start of IDs,
/// GALLERY_LOOKS is light, dark, or light,dark, GALLERY_SIZE is a text size, and GALLERY_STRICT=1 also
/// fails for a listed state with no sample.
@MainActor
final class GalleryUITests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment

    /// Every element of one look, from the front of the tree to its end. Each query and each property of an XCUIElement
    /// is a look of its own, and takes as long.
    @MainActor private struct Screen {
        let elements: [XCUIElementSnapshot]
        /// The texts of the bars of iOS.
        let bars: Set<String>
        var frame: CGRect { elements[0].frame }

        init(_ app: XCUIApplication) throws {
            func all(_ e: XCUIElementSnapshot) -> [XCUIElementSnapshot] { [e] + e.children.flatMap(all) }
            elements = all(try app.snapshot())
            bars = Set(elements.filter { $0.elementType == .navigationBar }.flatMap { $0.children.flatMap(all) }.map(\.label))
        }

        subscript(id: String) -> XCUIElementSnapshot? { elements.first { $0.identifier == id } }

        /// Nil: there is none. Two with one ID are a fault.
        func one(_ id: String) throws -> XCUIElementSnapshot? {
            let all = elements.filter { $0.identifier == id }
            if all.count > 1 { throw Several(errorDescription: "\(all.count) elements have the ID \(id)") }
            return all.first
        }
    }

    private struct Several: LocalizedError { let errorDescription: String? }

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
        let fits: (XCUIElementAttributes?, Screen) -> Bool
    }

    private static func label(_ pattern: String) -> (XCUIElementAttributes?, Screen) -> Bool {
        { e, _ in e?.label.range(of: "^(\(pattern))$", options: .regularExpression) != nil }
    }
    private static let noElement: (XCUIElementAttributes?, Screen) -> Bool = { e, _ in e == nil }
    /// The part of the card that scrolls goes on under its footer, which begins over the time or the result.
    private static let underTheFooter: (XCUIElementAttributes?, Screen) -> Bool = { e, screen in
        // Never for the footer itself.
        guard let e, e.label.range(of: "^(Deny|Approve|Try|Close|Open|Check|Read the|[0-9]+ s)", options: .regularExpression) == nil else { return false }
        let first = screen["card.timeleft"] ?? screen["card.result"]
        // The space over the footer, and the fade over that: Theme.Size.scrollFade.
        let gap: CGFloat = 12 + 32
        return first.map { e.frame.maxY > $0.frame.minY - gap && e.frame.minY < screen.frame.maxY && e.identifier != $0.identifier } ?? false
    }
    private static let cards = ["card.", "phase.", "refused.", "fit.", "stress.", "demo."]
    private static let alerts = ["detail.banners.change", "detail.relay.remove__", "detail.settings.removeall"]

    private static let exceptions: [Exception] = [
        .init(kind: .all, states: ["selftest.", "icons.all"], why: "It tests the tools. No person sees it.") { _, _ in true },
        .init(kind: .all, why: "The mark of the gallery is not in the app.") { e, _ in e?.identifier == "gallery.state" },

        // Dynamic Type. The pictures with the size accessibility5 show each screen in the largest text.
        .init(kind: .dynamicType, says: "partially", why: "iOS stops the text of its bars at a size.") { e, screen in
            guard let e, e.elementType == .button || e.elementType == .staticText else { return false }
            return screen.bars.contains(e.label)
        },
        .init(kind: .dynamicType, says: "partially", states: cards,
              why: "Theme.TextLimit: the header, the time, the pinned line and the band stop growing, so that Deny and Approve stay on the screen.",
              fits: label("(SSH login|SSH access|Git commit|Git tag|Request)((, | from ).*)?|build.vm|mac.mini|Demo|DEMO|Nothing here is real|[0-9]+ s left|[0-9]+ warnings|Closing does not deny.*")),
        .init(kind: .dynamicType, says: "partially",
              why: "The text over it grows and pushes it off the screen, so the audit cannot follow it to the last size.") { e, screen in
            guard let e else { return false }
            return e.frame.minY > screen.frame.height / 4
        },
        .init(kind: .dynamicType, says: "partially", states: ["detail.about", "detail.settings", "detail.version", "detail.banners.change", "detail.relay.remove__"],
              why: "The same, for a text that the audit read from the picture.", fits: noElement),
        .init(kind: .dynamicType, says: "partially", states: ["detail.relay", "detail.banners.", "detail.key."],
              why: "The same, for the rows with a label and a value. Each run names other samples. Looked at in large, xxxLarge and accessibility5: each text grows.", fits: noElement),

        // Contrast. ContrastTests measures every color of the app on every surface that it stands on.
        .init(kind: .contrast, why: "A button that is off. WCAG 1.4.3 leaves it out, and a line beside it says what is missing.") { e, _ in
            guard let e else { return false }
            return e.elementType == .button && !e.isEnabled
        },
        .init(kind: .contrast, approveIsOff: true, why: "The same: the text inside of Approve.") { e, _ in e.map { $0.label == "Approve" || $0.label.hasPrefix("Approve ") } ?? true },
        .init(kind: .contrast, why: "The switch of a warning. Its text has 13 to 1. The audit takes the gray track, which has 3.9 to 1, and a control needs 3.") { e, _ in
            e?.identifier.hasPrefix("card.switch.") == true
        },
        .init(kind: .textClipped, states: ["card.files.long", "card.files.hostile"],
              why: "A path takes as many lines as it needs. Looked at on the iPhone 17 at large, xxxLarge and accessibility5: each one is whole.", fits: noElement),
        .init(kind: .textClipped, states: ["detail.version.testflight"],
              why: "The label goes over its value when the text grows. Looked at in large, xxxLarge and accessibility5: it is whole.",
              fits: label("Opens until about")),
        .init(kind: .contrast, says: "nearly passed", states: ["detail.unexpected."], why: "The end of the screen cuts the link. A person scrolls to it.") { e, screen in
            e.map { $0.label == "Show details" && $0.frame.maxY > screen.frame.maxY } ?? false
        },
        .init(kind: .contrast, states: ["demo.card.unknown"], why: "The same: Try Approve.", fits: noElement),
        .init(kind: .contrast, states: ["card.agent.", "card.login.", "card.git.", "card.files.", "card.sheet.small", "stress.", "fit."],
              why: "The footer of the card covers it. A person scrolls to it.", fits: underTheFooter),
        .init(kind: .contrast, states: ["card.files.long.open"], why: "The same: the last line of the list stands in the fade over the buttons.", fits: noElement),
        .init(kind: .contrast, states: ["card.sheet"], why: "The home screen under the sheet. Nobody can read it there.", fits: label("Waiting|Relays|Keys|Git commit")),
        .init(kind: .contrast, states: ["detail.about", "detail.key.end"], why: "Dark text on white. The row begins at the soft edge of the bar of iOS.") { e, _ in
            e.map { $0.frame.minY < 130 } ?? false
        },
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
        .init(kind: .sufficientElementDescription, states: ["detail.hosts__"], why: "The name of a host, as it is.", fits: label("gitlab\\.com")),
        .init(kind: .sufficientElementDescription, states: ["stress.tag.lookalike", "card.git.tag__", "phase.approved.tag", "detail.serversetup.relay", "setup.step2"],
              why: "The message and the name of a tag, and a command, as they are.", fits: label("Denied\\.|“v1\\.4\\.0”|curl .*/get\\.sh .*")),
    ]

    private func exception(_ issue: XCUIAccessibilityAuditIssue, _ element: XCUIElementAttributes?, _ state: SampleState, _ name: String, _ screen: Screen) -> Exception? {
        Self.exceptions.first { x in
            x.kind.contains(issue.auditType) && (x.says.isEmpty || issue.compactDescription.contains(x.says))
                && (!x.approveIsOff || state.approve == .off) && (x.states.isEmpty || x.states.contains(where: name.hasPrefix)) && x.fits(element, screen)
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
    /// A new simulator can be too busy to answer a look. The wait for the gallery then looks again, until its own end.
    private var waitsForTheGallery = false

    override func record(_ issue: XCTIssue) {
        if waitsForTheGallery, issue.compactDescription.contains("Timed out while evaluating UI query") {
            print("the gallery did not answer, one more look: \(issue.compactDescription)")
        } else if mayMissPicture, issue.compactDescription.contains("Failed to get screenshot") {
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

    /// The findings of the audit. On a busy machine, one audit can look at a picture that is not complete. So a finding
    /// counts when a second audit has it too. For the contrast, it counts when the second audit finds any fault of contrast.
    private func audit(_ app: XCUIApplication, _ screen: Screen, _ state: SampleState, _ name: String) -> [String] {
        // The audit of Xcode 26.6 takes a text of the screen as a format, and "%s" in a command crashes
        // its service, which ends the whole run. `install.git` has the same page without it.
        if screen.elements.contains(where: { $0.elementType == .staticText && $0.label.contains("%s") }) {
            print("no audit of \(name): it shows a text with %s")
            return []
        }
        // The audit goes through all text sizes. Its large title can then move the page by 52 or 104 points, also after its end. An
        // audit of the contrast that looks beside the text, or at a text that the screen cuts, finds faults that are none, and
        // it misses real ones. So the contrast comes first and alone, when nothing has moved the page yet.
        let contrast = twice(name, sameElement: false) { self.faults(app, screen, state, name, .contrast) }
        let others = twice(name, sameElement: true) { self.faults(app, screen, state, name, self.checks(state).subtracting(.contrast)) }
        let cut = contrast.filter { Self.isCut($0, screen) }
        // Last, because it scrolls.
        return (contrast.filter { !Self.isCut($0, screen) } + others).map(\.line) + (cut.isEmpty ? [] : inView(cut, app, state, name))
    }

    /// The end of the screen goes through the text, so the audit measures a part of it.
    private static func isCut(_ f: Finding, _ screen: Screen) -> Bool {
        guard let e = f.element, !e.label.isEmpty else { return false }
        return e.frame.minY < screen.frame.maxY && e.frame.maxY > screen.frame.maxY
    }

    /// Scrolls the texts that the end of the screen cuts into view, and looks at the contrast there. Empty: they are good.
    /// What is not clear is a fault: a text that does not come into view, and each finding there, with any name or with none.
    /// An exception holds only for an element that is clear of the texts.
    private func inView(_ cut: [Finding], _ app: XCUIApplication, _ state: SampleState, _ name: String) -> [String] {
        guard let up = scroll(app, by: -200, to: cut, state, name, fits: { $0.minY > $1.height / 4 && $0.maxY < $1.maxY - 60 }) else {
            return cut.map { "\($0.line), and no audit saw it in view" }
        }
        // The bar of iOS ends near y 130. What this scroll put under it gets another look in its place, after a scroll back.
        let isUnderTheBar = { (f: Finding) in !f.isExcused && !Self.touches(f, up.places) && (f.element?.frame.minY ?? 130) < 130 }
        let under = up.found.filter(isUnderTheBar)
        var bad = up.found.filter { !isUnderTheBar($0) && (!$0.isExcused || Self.touches($0, up.places)) }.map { "\($0.line), in view" }
        if bad.isEmpty { for (f, place) in zip(cut, up.places) { print("audit, good in view at \(place): \(f.line)") } }
        if under.isEmpty { return bad }

        guard let back = scroll(app, by: 200, to: under, state, name, fits: { $0.minY >= 130 && $0.maxY <= $1.maxY }) else {
            return bad + under.map { "\($0.line), under the bar, and no audit saw it in its place" }
        }
        // The end of the screen cuts the first texts again. They had their look.
        let again = back.found.filter { f in
            let isDone = f.isExcused || Self.isCut(f, back.screen) && cut.contains { Self.isSame($0, f.element) }
            return !isDone || Self.touches(f, back.places)
        }
        if again.isEmpty { for (f, place) in zip(under, back.places) { print("audit, good in its place at \(place): \(f.line)") } }
        bad += again.map { "\($0.line), after the scroll back" }
        return bad
    }

    /// Moves the page until each of the texts is at a place that fits, and looks at its contrast there. Nil: one of them does
    /// not get there, or no audit ended.
    private func scroll(_ app: XCUIApplication, by points: CGFloat, to texts: [Finding], _ state: SampleState, _ name: String,
                        fits: (CGRect, CGRect) -> Bool) -> (screen: Screen, places: [CGRect], found: [Finding])? {
        // The audit of the text sizes can move the page after the finding, so nobody knows how far the way is.
        for _ in 0..<3 {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: points < 0 ? 0.7 : 0.4))
            // The finger stops before it goes up, so the page does not roll on.
            from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: points)), withVelocity: .slow, thenHoldForDuration: 0.3)
            guard let screen = try? Screen(app) else { return nil }
            let same = texts.map { f in screen.elements.filter { Self.isSame(f, $0) }.map(\.frame) }
            // Two texts with one name: it is not clear which one the finding means.
            if same.contains(where: { $0.count > 1 }) {
                print("audit, two texts of \(name) with one name, at \(same)")
                return nil
            }
            let places = same.compactMap(\.first)
            if places.count == texts.count, places.allSatisfy({ fits($0, screen.frame) }) {
                return findings(app, screen, state, name, .contrast).map { (screen, places, $0) }
            }
            print("audit, after a scroll by \(points) of \(name), at \(same)")
        }
        return nil
    }

    private static func isSame(_ f: Finding, _ e: XCUIElementAttributes?) -> Bool {
        f.element != nil && f.element?.label == e?.label && f.element?.elementType == e?.elementType
    }

    /// Also true when it is not clear: the finding names no element, or one with no place.
    private static func touches(_ f: Finding, _ places: [CGRect]) -> Bool {
        guard let e = f.element, !e.frame.isEmpty else { return true }
        return places.contains(where: e.frame.intersects)
    }

    /// Two audits of the contrast can name another element for the same fault. So with sameElement false, a fault counts when
    /// both audits find one, with any name.
    private func twice(_ name: String, sameElement: Bool, _ look: () -> [Finding]?) -> [Finding] {
        guard let first = look(), !first.isEmpty else { return [] }
        guard let second = look() else { return first }
        let again = Set(second.map(\.key))
        let (both, once) = (first.filter { sameElement ? again.contains($0.key) : !second.isEmpty }, first.filter { sameElement ? !again.contains($0.key) : second.isEmpty })
        for f in once { print("audit, found only once: \(f.line)") }
        // What only the second look names counts too. Else it gets lost when the first one names only a text that is good in view.
        let seen = Set(first.map(\.key))
        return sameElement || both.isEmpty ? both : both + second.filter { !seen.contains($0.key) }
    }

    /// Screens with no picture, or whose audit never ended. A few can happen on a busy machine.
    private var slow: [String] = []

    /// isExcused: an exception fits it, so it is only printed. After a scroll, it is a fault all the same when it has no
    /// element or touches a text that the scroll is for.
    private typealias Finding = (key: String, line: String, element: XCUIElementAttributes?, isExcused: Bool)

    private func faults(_ app: XCUIApplication, _ screen: Screen, _ state: SampleState, _ name: String, _ checks: XCUIAccessibilityAuditType) -> [Finding]? {
        findings(app, screen, state, name, checks)?.filter { !$0.isExcused }
    }

    /// Nil: the audit did not end in time, twice.
    private func findings(_ app: XCUIApplication, _ screen: Screen, _ state: SampleState, _ name: String, _ checks: XCUIAccessibilityAuditType) -> [Finding]? {
        for _ in 0..<2 {
            var found: [Finding] = []
            do {
                try app.performAccessibilityAudit(for: checks) { issue in
                    // Each use of `issue.element` searches the screen again, and takes 2 s when the element is gone.
                    let e = issue.element.map(Self.look)
                    let key = "\(name): \(issue.compactDescription) [\(e?.identifier ?? "") \(e?.label ?? "no element")"
                    let line = "\(key) \(e.map { "type \($0.elementType.rawValue) \($0.frame)" } ?? "")] \(issue.detailedDescription)"
                    let x = self.exception(issue, e, state, name, screen)
                    if let x { print("audit, only reported: \(line) \(x.why)") }
                    found.append((key, line, e, x != nil))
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
        let app = try walk(wanted, looks: env["GALLERY_LOOKS"] ?? "light") { app, screen, state, name in
            seen.insert(state.id)
            if let taken = picture(app, name) {
                let shot = XCTAttachment(screenshot: taken)
                shot.name = name
                shot.lifetime = .keepAlways
                add(shot)
            }
            problems += Self.found(Self.buttonProblems(screen, state).map { "\(name): \($0)" })
            problems += Self.found(audit(app, screen, state, name))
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
        Self.report(problems)
    }

    /// Prints each problem at once. A crash of the test program loses the failures of a test that did not end, and `build.sh`
    /// gives no second try after such a line.
    private static func found(_ problems: [String]) -> [String] {
        for p in problems { print("gallery found: \(p.split(whereSeparator: \.isNewline).joined(separator: " "))") }
        fflush(stdout)
        return problems
    }

    /// One failure of one line for each problem, so that `build.sh` can name all of them at the end of its log.
    private static func report(_ problems: [String]) {
        for p in problems { XCTFail(p.split(whereSeparator: \.isNewline).joined(separator: " ")) }
    }

    /// The check must fail on a refused card that shows Approve. If it does not, no result here counts.
    func testTheCheckFindsABadRefusal() throws {
        var problems: [String] = []
        let app = try walk(SampleState.badRefusal, looks: "light") { _, screen, state, _ in problems += Self.buttonProblems(screen, state) }
        app.terminate()
        // Strict: the test fails when the assertion in it passes.
        XCTExpectFailure("the sample is wrong on purpose") { XCTAssertEqual(problems, []) }
        XCTAssertEqual(problems, ["shows Approve, and must not"])
    }

    // MARK: The question about banners

    /// A relay asks for the push address. `Turn on banners` works only after the owner turned the switch on.
    func testTheSwitchUnlocksTheBanners() throws {
        var seen: [String] = [], lost = 0
        let app = try walk("sheet.banners.direct.switch,sheet.banners.older.switch", looks: "light") { app, _, state, _ in
            seen.append(state.id)
            let yes = app.buttons["Turn on banners"], own = app.descendants(matching: .any)["banners.switch.own"], startsOn = state.id.hasSuffix(".on")
            XCTAssertTrue(app.buttons["Not now"].isEnabled, state.id)
            XCTAssertEqual(yes.isEnabled, startsOn, state.id)
            /// Waits until it is true, for 5 seconds.
            func comes(_ done: () -> Bool) -> Bool {
                let end = Date().addingTimeInterval(5)
                while !done(), Date() < end { Thread.sleep(forTimeInterval: 0.1) }
                return done()
            }
            for isOn in [!startsOn, startsOn] {
                let moved = { own.value as? String == (isOn ? "1" : "0") }
                own.tap()
                // On a busy Mac, a tap can do nothing: the action of the switch does not run. Then the switch stands as before, and
                // one more tap is fair, one time in this test. A switch that moves two times for one tap does not move here either.
                if !comes(moved) {
                    lost += 1
                    print("\(state.id): the tap on the switch got lost, one more")
                    own.tap()
                }
                XCTAssertTrue(comes(moved), "\(state.id): the switch does not move")
                XCTAssertTrue(comes { yes.isEnabled == isOn }, "\(state.id) after a tap on the switch")
            }
        }
        app.terminate()
        XCTAssertLessThanOrEqual(lost, 1, "the switch ignores taps")
        XCTAssertEqual(Set(seen), ["sheet.banners.direct.switch", "sheet.banners.direct.switch.on", "sheet.banners.older.switch"])
    }

    // MARK: The room of a notification

    /// iOS cuts off a card that is higher than its room, and says nothing. So every button must stand inside.
    func testTheButtonsStayInTheRoom() throws { try checkTheRoom("large") }
    func testTheButtonsStayInTheRoomInTheLargestSmallText() throws { try checkTheRoom("xxxLarge") }
    func testTheButtonsStayInTheRoomInLargeText() throws { try checkTheRoom("accessibility1") }
    func testTheButtonsStayInTheRoomInTheLargestText() throws { try checkTheRoom("accessibility5") }

    private func checkTheRoom(_ size: String) throws {
        let room = Self.room, actions = ["deny", "approve", "tryagain", "denyagain", "openapp", "close", "checkagain"].map { "card.\($0)" }
        var problems: [String] = [], count = 0
        func look(_ screen: Screen, _ name: String) throws -> ([String], Int) {
            var found: [String] = []
            let frame: CGRect
            do { frame = try XCTUnwrap(screen.one("sample.card"), name).frame } catch let e as Several { return (["\(name): \(e.localizedDescription)"], 0) }
            let buttons = screen.elements.filter { $0.elementType == .button && actions.contains($0.identifier) }
            if frame.height > room + 0.5 { found.append("\(name): the card is \(frame.height) high, and \(room) show") }
            for b in buttons where b.frame.minY < frame.minY || b.frame.maxY > frame.minY + room {
                found.append("\(name): \(b.label) ends at \(b.frame.maxY - frame.minY), and \(room) show")
            }
            return (found, buttons.count)
        }
        let app = try walk("phase.,refused.", looks: "light", size: size, room: room) { app, screen, _, name in
            guard screen["sample.card"] != nil else { return } // Not a card of a request.
            // The card and its buttons move one after the other. A fault stays, so only one that stays for 5 seconds counts.
            let end = Date().addingTimeInterval(5)
            var found: [String] = [], buttons = 0
            repeat {
                (found, buttons) = try look(Self.waitUntilStill(app, screen), name)
            } while !found.isEmpty && Date() < end
            problems += Self.found(found)
            count += buttons
        }
        app.terminate()
        XCTAssertGreaterThan(count, 40, "the walk found no buttons")
        Self.report(problems)
    }

    /// With no buttons, the card ends under its last text. It keeps no empty room for them.
    func testNoGapUnderTheResultWithoutButtons() throws {
        // The symbol goes lower than one line of text, and not lower than two.
        let oneLine = ["phase.approved.login", "phase.sending", "phase.sending.deny", "phase.elsewhere.approved", "phase.approved.git"]
        let twoLines = ["phase.waiting.faceid", "phase.timeup"]
        // This one has a link under its text.
        let states = oneLine + twoLines + ["phase.denied"]
        var gaps: [String: CGFloat] = [:]
        let app = try walk(states.joined(separator: ","), looks: "light", size: "large", room: Self.room) { app, _, state, _ in
            guard states.contains(state.id) else { return }
            @MainActor func gap() throws -> CGFloat? {
                let screen = try Screen(app)
                let last = try ["card.result", "card.unexpected"].compactMap { try screen.one($0)?.frame.maxY }.max()
                return try last.map { try XCTUnwrap(screen.one("sample.card")).frame.maxY - $0 }
            }
            // The card and its text move one after the other, so the space must stay the same for a second.
            var now = try gap(), since = Date()
            let end = Date().addingTimeInterval(20)
            while Date().timeIntervalSince(since) < 1, Date() < end {
                Thread.sleep(forTimeInterval: 0.1)
                let next = try gap()
                if next != now { (now, since) = (next, Date()) }
            }
            gaps[state.id] = try XCTUnwrap(now, state.id)
        }
        app.terminate()
        print("the space under the result: \(gaps.sorted { $0.key < $1.key })")
        for id in states { XCTAssertLessThanOrEqual(try XCTUnwrap(gaps[id], id), 20, "\(id) has a gap under its result") }
        for same in [oneLine, twoLines] {
            for id in same { XCTAssertEqual(try XCTUnwrap(gaps[id]), try XCTUnwrap(gaps[same[0]]), accuracy: 1, "\(id) ends as \(same[0])") }
        }
    }

    /// The card finds its height in steps. A slow Mac can show one of them, so this waits until two looks are equal.
    private static func waitUntilStill(_ app: XCUIApplication, _ screen: Screen) throws -> Screen {
        var last = screen
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.25)
            let now = try Screen(app)
            if now.elements.map(\.frame) == last.elements.map(\.frame) { return now }
            last = now
        }
        return last
    }

    /// All properties from one look.
    private static func look(_ e: XCUIElement) -> XCUIElementAttributes {
        if let once = try? e.snapshot() { return once }
        return e
    }

    /// `NotificationSpace.height`, for this screen.
    private static var room: CGFloat { (XCUIScreen.main.screenshot().image.size.height * 0.6).rounded(.down) }

    private func walk(_ wanted: String, looks: String, size: String? = nil, room: CGFloat? = nil, _ visit: (XCUIApplication, Screen, SampleState, String) throws -> Void) throws -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-gallery", wanted, "-gallery-look", looks, "-gallery-sheets", "full", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        if let room { app.launchArguments += ["-gallery-room", "\(room)"] }
        if let size = size ?? env["GALLERY_SIZE"], !size.isEmpty { app.launchArguments += ["-gallery-size", size] }
        app.launch()
        let marker = app.descendants(matching: .any)["gallery.state"]
        waitsForTheGallery = true
        let started = (0..<3).contains { _ in marker.waitForExistence(timeout: 60) }
        waitsForTheGallery = false
        guard started else {
            XCTFail("the gallery did not start")
            return app
        }
        var last = ""
        while true {
            guard let (name, screen) = next(app, after: last) else {
                XCTFail("the gallery stopped after '\(last)'")
                return app
            }
            if name == "done" { return app }
            last = name
            let id = name.components(separatedBy: "__")[0]
            let state = try XCTUnwrap(SampleState.all.first { $0.id == id }, id)
            // The gallery gave up on this sample, and says why.
            if let fault = screen["gallery.state"]?.label, fault != "Gallery" { XCTFail(fault) } else { try visit(app, screen, state, name) }
            let ready = XCTDarwinNotificationExpectation(notificationName: "agent-sign.gallery.ready")
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName("agent-sign.gallery.next" as CFString), nil, nil, true)
            // A look keeps the app busy, so there is none before the next sample is ready. `next` looks again if this fails.
            _ = XCTWaiter.wait(for: [ready], timeout: 10)
        }
    }

    /// The next state that the gallery shows, and the elements of the same look at the screen. An expectation of XCTest
    /// looks only once in a second, and there are hundreds of states.
    private func next(_ app: XCUIApplication, after last: String) -> (String, Screen)? {
        let end = Date().addingTimeInterval(90)
        while Date() < end {
            if let screen = try? Screen(app), let now = screen["gallery.state"]?.value as? String, !now.isEmpty, now != last { return (now, screen) }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return nil
    }

    private static func buttonProblems(_ screen: Screen, _ state: SampleState) -> [String] {
        var buttons: [String: [SampleState.Button]] = [:]
        for id in [SampleState.approveID, SampleState.denyID] {
            buttons[id] = screen.elements.filter { $0.identifier == id }.map { .init(frame: $0.frame, enabled: $0.isEnabled) }
        }
        return state.problems(buttons, screen: screen.elements.first { $0.elementType == .window }?.frame ?? .zero, minHeight: 44)
    }
}
#endif
