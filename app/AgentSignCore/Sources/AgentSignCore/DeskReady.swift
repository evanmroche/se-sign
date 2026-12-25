import Foundation

/// When the desk card may be answered. The owner can be typing for another app while it comes up, so a
/// key or a click that was meant for that app must do nothing here. Pure: every time is in seconds of
/// one clock that the caller gives.
struct DeskReady: Equatable {
    /// The card must be on the screen this long with its final content.
    static let wait: TimeInterval = 1
    /// And no key and no mouse button was pressed for this long, in any app.
    static let quiet: TimeInterval = 0.5
    /// After this long the card says why its buttons are off.
    static let longTyping: TimeInterval = 5

    private var shown: TimeInterval
    /// The last press that says "the owner does something else". Each press counts until the card is
    /// ready. After that, a click on the card itself does not.
    private var lastPress = -TimeInterval.infinity
    private var picked = -TimeInterval.infinity
    private var gotKeyboard = -TimeInterval.infinity
    /// Stays true, so that the buttons do not flicker while the owner types elsewhere.
    private(set) var isReady = false

    init(shownAt now: TimeInterval) { shown = now }

    /// Other content, or the card came back.
    mutating func restart(_ now: TimeInterval) {
        shown = now
        isReady = false
    }

    /// Another time needs a new look before Approve. Deny goes on.
    mutating func pickedATime(_ now: TimeInterval) { picked = now }

    /// Return and Esc wait a moment after the card got the keyboard.
    mutating func gotTheKeyboard(_ now: TimeInterval) { gotKeyboard = now }

    /// `press`: when the last press was, as far as it is known now. `onCard`: it was a click on this card.
    mutating func look(_ now: TimeInterval, press: TimeInterval, onCard: Bool = false) {
        if !(isReady && onCard) { lastPress = max(lastPress, press) }
        if !isReady, atLeast(Self.wait, since: shown, now), atLeast(Self.quiet, since: lastPress, now) { isReady = true }
    }

    func approveIsReady(_ now: TimeInterval) -> Bool { isReady && atLeast(Self.wait, since: picked, now) }

    /// Asked with what was true just before the press. False on a card that looks ready: the owner
    /// typed until now, so it waits again.
    mutating func mayAnswer(_ now: TimeInterval, byKey: Bool) -> Bool {
        guard isReady else { return false }
        guard atLeast(Self.quiet, since: lastPress, now) else {
            isReady = false
            return false
        }
        return !byKey || atLeast(Self.quiet, since: gotKeyboard, now)
    }

    /// The owner still types, long after the card came up.
    func isTyping(_ now: TimeInterval) -> Bool {
        !isReady && atLeast(Self.longTyping, since: shown, now) && !atLeast(Self.quiet, since: lastPress, now)
    }

    /// 0.1 + 0.2 is not 0.3 for a computer.
    private func atLeast(_ s: TimeInterval, since t: TimeInterval, _ now: TimeInterval) -> Bool { now - t >= s - 1e-6 }
}

/// Where the desk card stands on its screen. In points, with y upward as on the Mac.
enum DeskPlace {
    /// The free edge over and under the card together, and from the top of the screen to a new card.
    static let margin: CGFloat = 40, top: CGFloat = 0.12

    /// The most height that a card may have.
    static func space(_ screen: CGRect) -> CGFloat { max(0, screen.height - margin) }

    /// `now`: the frame of the card, when it is on the screen already. Then its top edge and its middle
    /// stay, also after the owner moved it. It goes up only when its end would leave the screen.
    static func frame(_ size: CGSize, now: CGRect?, screen: CGRect) -> CGRect {
        let top = now?.maxY ?? screen.maxY - screen.height * Self.top
        let middle = now?.midX ?? screen.midX
        var y = top - size.height
        if y < screen.minY + margin / 2 { y = min(screen.minY + margin / 2, max(screen.minY, screen.maxY - margin / 2 - size.height)) }
        return CGRect(x: (middle - size.width / 2).rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    /// The frame at one moment of a change, on whole points. An edge that both frames share does not move.
    static func between(_ a: CGRect, _ b: CGRect, _ part: CGFloat) -> CGRect {
        func at(_ x: CGFloat, _ y: CGFloat) -> CGFloat { (x + (y - x) * part).rounded() }
        let left = at(a.minX, b.minX), right = at(a.maxX, b.maxX), bottom = at(a.minY, b.minY), top = at(a.maxY, b.maxY)
        return CGRect(x: left, y: bottom, width: right - left, height: top - bottom)
    }
}
