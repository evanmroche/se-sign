#if os(macOS)
import AppKit
import XCTest
@testable import AgentSignCore

/// What moves on the real panel, and the sound of a new request. The panels are beside the screen.
@MainActor
final class DeskMotionTests: XCTestCase {
    private let screen = CGRect(x: -20_000, y: -20_000, width: 1440, height: 875)
    private let defaults = UserDefaults(suiteName: "desk-motion-tests")!
    private var approver: PanelApprover!
    private var plays = 0

    override func setUp() async throws {
        defaults.removePersistentDomain(forName: "desk-motion-tests")
        Theme.lessMotion = false
        plays = 0
    }

    override func tearDown() async throws {
        approver?.close()
        Theme.lessMotion = nil
    }

    private func start(sound: Bool = true) {
        approver = PanelApprover(hooks: .init(playsSound: { sound }), screen: screen, defaults: defaults)
        approver.play = { [unowned self] in plays += 1 }
    }

    private func card(_ id: String, _ phase: RequestPhase = .notReady) -> DeskCard {
        var (request, review) = DeskSampleRequest.make()
        request.id = id
        return DeskCard(request: request, review: review, relay: "vm", phase: phase, deadline: Date().addingTimeInterval(60))
    }

    /// As DeskSigner asks, from a thread of its own.
    private func ask(_ c: DeskCard) {
        nonisolated(unsafe) let c = c
        let a = approver!
        Thread.detachNewThread { _ = a.ask(c) }
        XCTAssertTrue(until { a.window?.controller.requestID == c.request.id && a.window?.controller.isAsking == true })
    }

    private func until(_ seconds: TimeInterval = 5, _ isTrue: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !isTrue() {
            guard Date() < end else { return false }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        return true
    }

    /// A new person learns from it what a card tells.
    func testTheSampleRequestShowsWhatACardShows() throws {
        let now = Date(timeIntervalSince1970: 1_800_006_060), (request, review) = DeskSampleRequest.make(now: now)
        XCTAssertEqual(review.status, .approvable)
        let m = CardModel(review, relay: request.relay, state: CardState(phase: .ready, timeLeft: 50, now: now), words: .mac)
        XCTAssertEqual(m.files?.count, 2, "checked against real git objects")
        XCTAssertTrue("\(m)".contains("ada on Sample"))
        XCTAssertTrue(m.claims.contains { $0.value.text.contains("Claude Code") })
        XCTAssertThrowsError(try SSHPublicKey(blob: XCTUnwrap(Data(base64Encoded: request.publicKey))), "no key can sign it")
    }

    func testOneSoundForEachRequest() {
        start()
        ask(card("a"))
        XCTAssertEqual(plays, 1)
        // The PIN is a second question on the same card.
        ask(card("a", .pin(.first)))
        XCTAssertEqual(plays, 1)
        // The card was away, and comes again for the same request.
        approver.close()
        XCTAssertNil(approver.window)
        ask(card("a"))
        XCTAssertEqual(plays, 1)
        approver.close()
        ask(card("b"))
        XCTAssertEqual(plays, 2)
    }

    func testNoSoundWithTheSettingOff() {
        start(sound: false)
        ask(card("a"))
        XCTAssertEqual(plays, 0)
    }

    /// After Approve the panel gets small step by step. Its top edge and its middle do not move.
    func testTheWayToTheSmallPanel() throws {
        start()
        ask(card("a"))
        let panel = try XCTUnwrap(approver.window?.panel), first = panel.frame
        XCTAssertEqual(first.width, Theme.Size.cardWidth)
        approver.show(card("a", .waitingForOwner(.yubiKey))) { _ in }
        var frames: [CGRect] = []
        XCTAssertTrue(until {
            if frames.last != panel.frame { frames.append(panel.frame) }
            return panel.frame.width == Theme.Size.smallPanelWidth
        })
        // A slow Mac draws few steps, so their number says nothing. Each one is on the way.
        let last = try XCTUnwrap(frames.last)
        XCTAssertTrue(frames.contains { $0.width < first.width && $0.width > last.width }, "it went there in one step")
        for f in frames {
            let part = Double((first.width - f.width) / (first.width - last.width))
            XCTAssertEqual(f.height, DeskPlace.between(first, last, part).height, accuracy: 4)
            XCTAssertEqual(f.maxY, first.maxY)
            XCTAssertEqual(f.midX, first.midX, accuracy: 0.5)
        }
        XCTAssertEqual(frames.map(\.width), frames.map(\.width).sorted(by: >))
        XCTAssertEqual(frames.map(\.height), frames.map(\.height).sorted(by: >))
    }

    func testReduceMotionCutsToTheSmallPanel() throws {
        Theme.lessMotion = true
        start()
        ask(card("a"))
        let panel = try XCTUnwrap(approver.window?.panel), first = panel.frame.width
        approver.show(card("a", .waitingForOwner(.yubiKey))) { _ in }
        var widths: Set<CGFloat> = []
        XCTAssertTrue(until {
            widths.insert(panel.frame.width)
            return panel.frame.width == Theme.Size.smallPanelWidth
        })
        XCTAssertEqual(widths, [first, Theme.Size.smallPanelWidth])
    }

    /// The end of a request stays until the next card is there, and then it goes.
    func testTheNextRequestTakesThePlace() throws {
        start()
        ask(card("a"))
        approver.show(card("a", .approved)) { _ in }
        let old = try XCTUnwrap(approver.window)
        XCTAssertTrue(until { old.controller.state.phase == .approved })
        nonisolated(unsafe) let next = card("b")
        let a = approver!
        Thread.detachNewThread { _ = a.ask(next) }
        var wasEmpty = false
        XCTAssertTrue(until {
            if a.window == nil { wasEmpty = true }
            return a.window?.controller.requestID == "b"
        })
        XCTAssertFalse(wasEmpty)
        XCTAssertTrue(old.panel.ignoresMouseEvents, "a click is for the new card")
        XCTAssertTrue(until { !old.panel.isVisible })
        let new = try XCTUnwrap(a.window?.panel)
        XCTAssertTrue(until { new.alphaValue == 1 && abs(new.frame.midX - screen.midX) <= 0.5 })
    }

    /// The next request ended while it waited, so the old card closes itself as always.
    func testTheEndStillClosesWhenTheNextRequestIsGone() throws {
        start()
        ask(card("a"))
        approver.show(card("a", .approved)) { _ in }
        let old = try XCTUnwrap(approver.window)
        XCTAssertTrue(until { old.controller.state.phase == .approved })
        nonisolated(unsafe) let next = card("b")
        let a = approver!
        Thread.detachNewThread { _ = a.ask(next) }
        XCTAssertTrue(until { old.controller.waitsForNext })
        a.dismiss()
        XCTAssertTrue(until { !old.panel.isVisible })
        XCTAssertNil(a.window)
    }

    func testBetween() {
        let a = CGRect(x: 100, y: 200, width: 460, height: 401), b = CGRect(x: 150, y: 420, width: 360, height: 181)
        XCTAssertEqual(DeskPlace.between(a, b, 0), a)
        XCTAssertEqual(DeskPlace.between(a, b, 1), b)
        for part in stride(from: 0.0, through: 1, by: 0.07) {
            let f = DeskPlace.between(a, b, part)
            XCTAssertEqual(f.maxY, 601)
            XCTAssertEqual(f.midX, 330, accuracy: 0.5, "on whole points")
            XCTAssertEqual(f, f.integral)
        }
    }
}
#endif
