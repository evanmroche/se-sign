import Foundation

/// How the card uses its room. Both apps, a sheet and a notification use this one rule.
public enum CardFit: Equatable, Sendable {
    /// The header, the act, the notices and the footer are fixed. The rows between them scroll.
    case full
    /// They do not fit. The act and the notices scroll with the rows, one line under the header
    /// names the notices, and Approve waits until their end was on the screen.
    case compact

    /// The heights that the parts want.
    public struct Heights: Equatable, Sendable {
        public var header: CGFloat = 0
        /// The act, the notices, the times and the block under them.
        public var top: CGFloat = 0
        public var footer: CGFloat = 0
        public init(header: CGFloat = 0, top: CGFloat = 0, footer: CGFloat = 0) {
            self.header = header
            self.top = top
            self.footer = footer
        }
    }

    /// `middle`: the least height that must stay for the rows.
    public init(_ h: Heights, middle: CGFloat, space: CGFloat) {
        self = h.header + h.top + h.footer + middle <= space ? .full : .compact
    }

    /// The form after the heights changed. A card that is compact stays so: only another space or
    /// another text size makes it full again. So a tap never moves the act.
    public func after(_ h: Heights, middle: CGFloat, space: CGFloat) -> CardFit {
        self == .compact ? .compact : CardFit(h, middle: middle, space: space)
    }
}
