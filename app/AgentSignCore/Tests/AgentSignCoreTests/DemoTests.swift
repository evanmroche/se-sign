#if os(macOS)
import AppKit
import SwiftUI
import UserNotifications
import XCTest
@testable import AgentSignCore

/// The demo must never sign, send or keep anything, and no picture of it may look like an approval.
@MainActor
final class DemoTests: XCTestCase {
    /// Answers for Face ID when the test says so.
    private final class Prompt: DemoAsking {
        let isUsable: Bool
        private(set) var asked = 0
        private var answer: CheckedContinuation<Bool, Never>?
        private let lock = NSLock()
        private nonisolated(unsafe) var stops = 0

        init(isUsable: Bool = true) { self.isUsable = isUsable }

        var stopped: Bool { lock.withLock { stops > 0 } }
        func ask() async -> Bool {
            asked += 1
            return await withCheckedContinuation { answer = $0 }
        }
        func say(_ yes: Bool) {
            answer?.resume(returning: yes)
            answer = nil
        }
        nonisolated func stop() { lock.withLock { stops += 1 } }
    }

    private final class World {
        var now = Date(timeIntervalSince1970: 1_800_006_060)
        var prompts: [Prompt] = []
        var hasFaceID = true
    }

    private let world = World()

    private func demo(_ e: DemoExample = .login, _ phase: DemoController.Phase = .open) -> DemoController {
        let world = world
        return DemoController(e, phase: phase, words: .iPhone, now: { world.now }, newPrompt: {
            world.prompts.append(Prompt(isUsable: world.hasFaceID))
            return world.prompts.last!
        })
    }

    private func settle(_ done: @escaping @MainActor () -> Bool) async {
        for _ in 0..<500 where !done() { try? await Task.sleep(nanoseconds: 2_000_000) }
    }

    // MARK: What the checks say

    func testTheRealChecksReadEachExample() {
        func review(_ e: DemoExample) -> Review { DemoRequest(e, now: world.now).review }
        for e in DemoExample.allCases where e != .refused {
            XCTAssertNil(review(e).refusal, "\(e)")
            XCTAssertEqual(CardText.oneLine(review(e)), e.title)
        }
        XCTAssertEqual(review(.refused).refusal, .payloadMismatch)
        XCTAssertEqual(review(.unknownHost).unknownHostKey?.hasPrefix("SHA256:"), true)
        XCTAssertEqual(review(.access).durations, [900, 3600, 14400, 28800])
        // Nothing signed it, so no row says who did.
        XCTAssertTrue(DemoExample.allCases.allSatisfy { review($0).origin == nil })
        XCTAssertNotEqual(DemoRequest(.login, now: world.now).review.facts, DemoRequest(.login, now: world.now).review.facts, "the keys are new each time")
    }

    func testTheOrderOfTheExamples() {
        XCTAssertEqual(DemoExample.login.next, .commit)
        XCTAssertEqual(DemoExample.refused.next, .login)
        let run = DemoRun(.commit)
        run.next()
        XCTAssertEqual(run.card.example, .access)
    }

    // MARK: How it ends

    func testTryApproveEndsWithNothingSigned() async {
        let d = demo()
        d.tryApprove()
        XCTAssertEqual(d.phase, .asking)
        XCTAssertEqual(d.card.footer.result?.words, Words(.plain, "Look at the iPhone", "Demo only. Nothing is signed."))
        await settle { self.world.prompts[0].asked == 1 }
        world.prompts[0].say(true)
        await settle { d.phase == .over(.ended) }
        XCTAssertEqual(d.phase, .over(.ended))
        XCTAssertEqual(d.card.footer.result?.words.fact, "Demo ended. Nothing was signed.")
        XCTAssertTrue(world.prompts[0].stopped)
        d.tryApprove()
        d.deny()
        XCTAssertEqual(d.phase, .over(.ended))
        XCTAssertEqual(world.prompts.count, 1)
    }

    func testANoOfFaceIDGoesBackAndTheNextTryIsNew() async {
        let d = demo()
        d.tryApprove()
        await settle { self.world.prompts[0].asked == 1 }
        world.prompts[0].say(false)
        await settle { d.phase == .open }
        XCTAssertEqual(d.phase, .open)
        d.tryApprove()
        XCTAssertEqual(world.prompts.count, 2)
    }

    func testTheDemoWorksWithNoFaceID() {
        world.hasFaceID = false
        let d = demo()
        d.tryApprove()
        XCTAssertEqual(d.phase, .over(.ended))
        XCTAssertEqual(world.prompts.map(\.asked), [0])
        XCTAssertTrue(world.prompts[0].stopped)
    }

    func testDenyAndTheEndOfTheTime() async {
        let d = demo()
        d.deny()
        XCTAssertEqual(d.phase, .over(.denied))

        let late = demo()
        late.tryApprove()
        await settle { self.world.prompts.last?.asked == 1 }
        world.now += 59
        XCTAssertTrue(late.tick())
        XCTAssertEqual(late.phase, .asking)
        world.now += 1
        XCTAssertFalse(late.tick())
        XCTAssertEqual(late.phase, .over(.expired))
        XCTAssertTrue(world.prompts.last!.stopped)
        // An answer that comes after the end changes nothing.
        world.prompts.last!.say(true)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(late.phase, .over(.expired))
    }

    func testACardThatGoesAwayTakesThePromptWithIt() async {
        let d = demo()
        d.tryApprove()
        await settle { self.world.prompts[0].asked == 1 }
        d.stop()
        XCTAssertTrue(world.prompts[0].stopped)
        XCTAssertEqual(d.phase, .open)
        world.prompts[0].say(true)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(d.phase, .open)
    }

    /// The demo teaches the rules of the real card.
    func testTryApproveWaitsForTheSwitch() {
        let d = demo(.unknownHost)
        XCTAssertEqual(d.tryIsReady, false)
        d.tryApprove()
        XCTAssertEqual(d.phase, .open)
        d.set(.unknownHost, true)
        XCTAssertEqual(d.tryIsReady, true)
        let access = demo(.access)
        XCTAssertEqual(access.tryIsReady, true)
        access.pick(28800)
        XCTAssertEqual(access.tryIsReady, false)
        XCTAssertNil(demo(.refused).tryIsReady)
    }

    // MARK: No card looks like an approval

    private var everyCard: [(name: String, demo: DemoController)] {
        DemoExample.allCases.flatMap { e in
            ([.open, .asking] + DemoController.End.allCases.map { .over($0) }).map { ("\(e) \($0)", demo(e, $0)) }
        }
    }

    func testNoModelHasApproveOrAWayOut() {
        for (name, d) in everyCard {
            XCTAssertNil(d.card.approve, name)
            XCTAssertTrue(d.card.footer.buttons.allSatisfy { $0.action == .deny }, name)
            XCTAssertNil(d.card.trustLink, name)
            XCTAssertNil(d.card.footer.link, name)
            XCTAssertNil(d.card.footer.closesAfter, name)
            XCTAssertNotEqual(d.card.footer.result?.words.tone, .ok, name)
        }
    }

    func testEveryPictureHasTheBandAndNoSignOfAnApproval() throws {
        for (name, d) in everyCard {
            // The card stops when its window goes.
            let phase = d.phase, hasTry = d.tryIsReady != nil
            let p = CardViewTests.draw(DemoCard(DemoRun(d), space: .infinity, end: {}, onHeight: { _ in }))
            let band = try XCTUnwrap(p.frame("demo.band"), name)
            XCTAssertEqual(band.minY, 0, accuracy: 1, name)
            XCTAssertEqual(band.width, p.size.width, accuracy: 1, name)
            XCTAssertGreaterThanOrEqual(band.height, 32, name)
            XCTAssertNil(p.frame("card.approve"), name)
            XCTAssertNil(p.frame("card.trust"), name)
            XCTAssertEqual(p.frame("demo.try") != nil, hasTry, name)
            if case .over = phase { XCTAssertNotNil(p.frame("demo.next"), name) }
            XCTAssertTrue(p.elements.contains { $0.label.hasSuffix(", Demo") }, name)
            for e in p.elements { XCTAssertFalse(e.label.contains("Approved") || e.label.contains("Signed"), "\(name): \(e.label)") }
            XCTAssertFalse(try hasGreen(XCTUnwrap(p.picture)), name)
        }
    }

    private func hasGreen(_ b: NSBitmapImageRep) -> Bool {
        for y in stride(from: 0, to: b.pixelsHigh, by: 2) {
            for x in stride(from: 0, to: b.pixelsWide, by: 2) {
                guard let c = b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                if c.greenComponent > c.redComponent + 0.15, c.greenComponent > c.blueComponent + 0.15 { return true }
            }
        }
        return false
    }

    /// The check for green must find the mark of an approval, or it proves nothing.
    func testTheCheckForGreenFindsGreen() throws {
        XCTAssertTrue(try hasGreen(XCTUnwrap(CardViewTests.draw(Theme.Dot.ok.frame(width: 20, height: 20)).picture)))
    }

    /// Only the type of the controller makes a demo. The text of a relay does not.
    func testARelayWithTheNameDemoHasNoBand() {
        let v = CheckHardeningTests().login(pins: [:])
        let model = CardModel(v, relay: "Demo", state: CardState(phase: .ready, timeLeft: 48, now: world.now), words: .iPhone)
        let p = CardViewTests.draw(ApprovalCardView(model, actions: CardActions()))
        XCTAssertNil(p.frame("demo.band"))
        XCTAssertNil(p.frame("demo.try"))
        XCTAssertNotNil(p.frame("card.approve"))
    }

    // MARK: The banner

    func testOnlyTheBannerOfThisDeviceOpensTheDemo() {
        let own = DemoBanner.request()
        XCTAssertTrue(DemoBanner.isOwn(own))
        XCTAssertEqual(own.content.title, "Demo: Log in to web-01 as deploy")
        XCTAssertNil(own.content.sound)
        // iOS gives a push its own kind of trigger.
        XCTAssertFalse(DemoBanner.isOwn(UNNotificationRequest(identifier: "demo", content: own.content, trigger: nil)))
        let calendar = UNCalendarNotificationTrigger(dateMatching: DateComponents(hour: 1), repeats: false)
        XCTAssertFalse(DemoBanner.isOwn(UNNotificationRequest(identifier: "demo", content: own.content, trigger: calendar)))
        let real = UNMutableNotificationContent()
        real.categoryIdentifier = Banners.category
        XCTAssertFalse(DemoBanner.isOwn(UNNotificationRequest(identifier: "demo", content: real, trigger: own.trigger)))
    }

    // MARK: The source

    private static let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()

    private func code(_ path: String) throws -> String {
        let text = try String(contentsOf: Self.app.appendingPathComponent(path), encoding: .utf8)
        // Comments may name what the code must not use.
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.components(separatedBy: "//")[0] }.joined(separator: "\n")
    }

    private func names(_ word: String, in text: String) -> Bool { text.range(of: "\\b\(word)\\b", options: .regularExpression) != nil }

    private static let core = "AgentSignCore/Sources/AgentSignCore"

    func testTheDemoUsesNothingThatSignsSendsOrKeeps() throws {
        let folder = Self.core + "/Demo"
        let files = try FileManager.default.contentsOfDirectory(atPath: Self.app.appendingPathComponent(folder).path).filter { $0.hasSuffix(".swift") }
        XCTAssertGreaterThan(files.count, 3)
        let forbidden = ["Keys", "PhoneKey", "SecKey\\w*", "SecItem\\w*", "SecureEnclave", "RelayClient", "RelayCalls", "URLSession", "NWConnection",
                         "Store", "SharedStore", "UserDefaults", "FileManager", "HistoryEntry", "RequestController", "RequestServices", "SigningAttempt",
                         "KeychainAttempt", "RequestHaptic", "UI\\w*FeedbackGenerator", "AudioServices\\w*", "approved"]
        for f in files {
            let text = try code("\(folder)/\(f)")
            for word in forbidden { XCTAssertFalse(names(word, in: text), "\(f) names \(word)") }
        }
    }

    func testTheRealPathDoesNotKnowTheDemo() throws {
        for f in ["Keys", "RequestController", "RelayClient", "Store", "Checks", "UI/RequestCard", "Phone/PhoneEngine", "Phone/NotificationCards"] {
            XCTAssertFalse(names("\\w*Demo\\w*", in: try code("\(Self.core)/\(f).swift")), f)
        }
        XCTAssertFalse(names("\\w*Demo\\w*", in: try code("Service/NotificationService.swift")))
    }

    /// Only the two hosts of the demo make its card, and only its card makes the look.
    func testWhereADemoCardIsMade() throws {
        var cards: Set<String> = [], looks: Set<String> = []
        let all = try XCTUnwrap(FileManager.default.enumerator(at: Self.app, includingPropertiesForKeys: nil))
        for case let u as URL in all where u.pathExtension == "swift" && !u.path.contains("/.build/") && !u.path.contains("/build/")
            && !u.path.contains("/Tests/") && !u.path.contains("/Samples/") {
            let text = try code(String(u.path.dropFirst(Self.app.path.count + 1)))
            if text.contains("DemoCard(") { cards.insert(u.lastPathComponent) }
            if text.contains("DemoLook(") { looks.insert(u.lastPathComponent) }
        }
        XCTAssertEqual(cards, ["DemoView.swift", "NotificationViewController.swift"])
        XCTAssertEqual(looks, ["DemoCard.swift"])
    }

    /// The service extension gives each push the category of a real request.
    func testAPushKeepsNoCategoryOfItsOwn() throws {
        XCTAssertTrue(try code("Service/NotificationService.swift").contains("c.categoryIdentifier = Banners.category"))
        XCTAssertTrue(try code("Content/NotificationViewController.swift").contains("DemoBanner.isOwn(notification.request) ? showDemo() : showNoRequest"))
    }

    func testFaceIDHasANewContextForEachTry() throws {
        let text = try code("\(Self.core)/Demo/DemoPrompt.swift")
        XCTAssertEqual(text.components(separatedBy: "LAContext()").count, 2)
        XCTAssertTrue(text.contains("private nonisolated let context = LAContext()"))
        XCTAssertTrue(text.contains("touchIDAuthenticationAllowableReuseDuration = 0"))
        XCTAssertTrue(text.contains("defer { stop() }"))
        XCTAssertFalse(names("LAContext", in: try code("\(Self.core)/Demo/DemoController.swift")))
    }

    #if DEBUG
    /// The check of the pictures looks for the last words of each sample. Those of the demo have the word DEMO there.
    func testThePicturesOfTheDemoMustShowTheBand() throws {
        let text = try code("App/Samples/DemoSamples.swift")
        let made = text.components(separatedBy: "Sample(id, ends: [").dropFirst() + text.components(separatedBy: "Sample(\"demo.banner").dropFirst()
        XCTAssertEqual(made.count, 3)
        XCTAssertTrue(made.allSatisfy { $0.prefix(40).contains("\"DEMO\"") })
        for s in SampleState.all where s.id.hasPrefix("demo.") { XCTAssertEqual(s.approve, .no, s.id) }
    }
    #endif
}
#endif
