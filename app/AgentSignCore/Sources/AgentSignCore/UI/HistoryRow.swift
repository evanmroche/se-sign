import Foundation
#if canImport(SwiftUI)
import SwiftUI

/// The inside of a list row: a mark or a symbol, a title with a gray line under it, and something at
/// the right edge. In the largest text sizes that goes under the text.
public struct RowLabel<Lead: View, Trailing: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric(relativeTo: .body) private var column = Theme.Size.leadColumn
    private let title: String
    private let second: String?
    private let lines: Int?
    private let lead: Lead
    private let trailing: Trailing

    /// `lines`: cuts a longer title there. Only for a row that opens and then shows all of it.
    public init(_ title: String, _ second: String? = nil, lines: Int? = nil, @ViewBuilder lead: () -> Lead, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.second = second
        self.lines = lines
        self.lead = lead()
        self.trailing = trailing()
    }

    public var body: some View {
        let large = size.isAccessibilitySize
        #if os(macOS)
        let alignment = VerticalAlignment.center
        #else
        // As the marks in every other list of the app.
        let alignment = VerticalAlignment.firstTextBaseline
        #endif
        HStack(alignment: alignment, spacing: Theme.Size.leadGap) {
            lead.frame(width: column)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: Theme.drawnName(title)).textRole(.row)
                    .lineLimit(large ? nil : lines)
                    .accessibilityLabel(Text(verbatim: title))
                if let second { NameText(second).textRole(.note) }
                if large { trailing }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if !large { trailing }
        }
    }
}

public extension RowLabel where Trailing == EmptyView {
    init(_ title: String, _ second: String? = nil, lines: Int? = nil, @ViewBuilder lead: () -> Lead) {
        self.init(title, second, lines: lines, lead: lead) { EmptyView() }
    }
}

/// The symbol of a row, in the size of its text.
public struct RowSymbol: View {
    private let name: String
    private let color: Color

    public init(_ name: String, color: Color = Theme.Ink.secondary) {
        self.name = name
        self.color = color
    }

    public init(_ symbol: Symbols, color: Color = Theme.Ink.secondary) { self.init(symbol.rawValue, color: color) }

    public var body: some View {
        Image(systemName: name).textRole(.row, color: color).accessibilityHidden(true)
    }
}

public extension Tone {
    /// For a symbol. The words stand beside it.
    var dot: Color {
        switch self {
        case .ok: return Theme.Dot.ok
        case .notice: return Theme.Dot.warning
        case .danger: return Theme.Dot.danger
        case .plain, .gray, .busy: return Theme.Dot.idle
        }
    }
}

/// One line of the history: the symbol says how it ended. Green is only for an approval on this
/// device, and red only for a refusal.
public struct HistoryRow: View {
    private let entry: HistoryEntry
    private let time: String
    private let withKey: Bool
    private let isOpen: Bool

    /// `time`: as the page wants it. `withKey`: on the Mac, where more than one key can sign.
    /// `isOpen`: the whole act shows.
    public init(_ entry: HistoryEntry, time: String, withKey: Bool = false, isOpen: Bool = false) {
        self.entry = entry
        self.time = time
        self.withKey = withKey
        self.isOpen = isOpen
    }

    public var body: some View {
        let words = CardText.historyRow(entry, withKey: withKey)
        RowLabel(words.title, words.second, lines: isOpen ? nil : 2) {
            symbol
        } trailing: {
            Text(verbatim: time).textRole(.note).monospacedDigit()
        }
    }

    private var symbol: RowSymbol {
        switch entry.content {
        case .request(let r): return RowSymbol(CardText.symbol(r.result), color: CardText.tone(r.result).dot)
        case .event(let e, _): return RowSymbol(CardText.symbol(e))
        case .oldLine: return RowSymbol(.history)
        }
    }
}
#endif

public extension CardText {
    static func symbol(_ e: HistoryEntry.Event) -> Symbols {
        switch e {
        case .paired, .removedRelay: return .relay
        case .trusted, .removedHost: return .trustedHost
        case .madeKey, .deletedKey, .replacedKeys: return .key
        }
    }

    /// The two lines of a row. A refusal also says why, in our own words.
    static func historyRow(_ e: HistoryEntry, withKey: Bool = false) -> (title: String, second: String?) {
        guard case .request(let r) = e.content, r.result == .refused, let why = r.reason, why.hasPrefix(result(.refused)) else {
            return history(e, withKey: withKey)
        }
        return (r.act, "\(ShownText.oneLine(why)), \(r.relay)")
    }
}

/// Times in the lists of both apps, in the form of the owner's device.
public struct ListTime {
    private let now: Date
    let locale: Locale
    let calendar: Calendar

    public init(now: Date, locale: Locale, timeZone: TimeZone) {
        self.now = now
        self.locale = locale
        var c = Calendar(identifier: .gregorian)
        c.timeZone = timeZone
        calendar = c
    }

    public func clock(_ d: Date) -> String { CardText.clock(d, locale: locale, timeZone: calendar.timeZone) }

    /// "Today", "Yesterday", then the date.
    public func day(_ d: Date) -> String {
        if calendar.isDate(d, inSameDayAs: now) { return "Today" }
        if let before = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(d, inSameDayAs: before) { return "Yesterday" }
        return CardText.date(d, locale: locale, timeZone: calendar.timeZone)
    }

    /// For a list with no days: the time of today, else the day.
    public func short(_ d: Date) -> String { calendar.isDate(d, inSameDayAs: now) ? clock(d) : day(d) }

    /// Inside a sentence: "09:12", "yesterday, 09:12", "12 Jan 2027, 09:12".
    public func moment(_ d: Date) -> String {
        if calendar.isDate(d, inSameDayAs: now) { return clock(d) }
        let day = day(d)
        return "\(day == "Yesterday" ? "yesterday" : day), \(clock(d))"
    }

    /// Inside a sentence, for something that just ended: "today, 09:12", then as `moment`.
    public func recent(_ d: Date) -> String { calendar.isDate(d, inSameDayAs: now) ? "today, \(clock(d))" : moment(d) }

    /// An end that is near: "27 Jan".
    public func shortDay(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = locale
        f.timeZone = calendar.timeZone
        f.setLocalizedDateFormatFromTemplate("dMMM")
        return f.string(from: d)
    }

    public var instant: Date { now }

    /// How long something still lasts: "14 min", "7 h 59 min". Never more than there is.
    public func left(until end: Date) -> String {
        let minutes = max(1, Int(end.timeIntervalSince(now)) / 60)
        guard minutes >= 60 else { return "\(minutes) min" }
        return minutes % 60 == 0 ? "\(minutes / 60) h" : "\(minutes / 60) h \(minutes % 60) min"
    }

    /// Entries of one day, in the order they came.
    public struct Day: Identifiable {
        public var id: UUID? { entries.first?.id }
        public let name: String
        public var entries: [HistoryEntry]
    }

    public func days(_ entries: [HistoryEntry]) -> [Day] {
        var out: [Day] = []
        var start: Date?
        for e in entries {
            // A formatter for each of 500 entries is slow, so the day is compared as a date.
            let d = calendar.startOfDay(for: e.date)
            if d == start { out[out.count - 1].entries.append(e) } else { out.append(Day(name: day(e.date), entries: [e])) }
            start = d
        }
        return out
    }
}
