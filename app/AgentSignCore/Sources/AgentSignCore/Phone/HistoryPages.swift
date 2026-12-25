import Foundation

/// The page `History`: the entries by day, the newest first.
public struct HistoryPageModel {
    public struct Group: Identifiable {
        public var id: UUID
        public var name: String
        public var entries: [HistoryEntry]
        /// Lines from before this version have their own time in the text.
        public var isOld: Bool
    }

    public let groups: [Group]
    public let entries: [HistoryEntry]

    public static let empty = Words(.plain, "No requests yet", "Requests show here after you answer them, or when they expire.")
    public static let oldTitle = "Before this version"

    /// `rk`: only the requests of this relay.
    public init(_ all: [HistoryEntry], rk: String? = nil, time: ListTime) {
        entries = rk.map { rk in all.filter { $0.request?.rk == rk } } ?? all
        let old = entries.filter(\.isOldLine)
        groups = time.days(entries.filter { !$0.isOldLine }).compactMap { d in d.id.map { Group(id: $0, name: d.name, entries: d.entries, isOld: false) } }
            + (old.first.map { [Group(id: $0.id, name: Self.oldTitle, entries: old, isOld: true)] } ?? [])
    }
}

extension HistoryEntry {
    /// Nil: an event or an old line, which has no page.
    public var request: Request? {
        if case .request(let r) = content { return r }
        return nil
    }

    var isOldLine: Bool {
        if case .oldLine = content { return true }
        return false
    }
}

/// The page of one request in the history.
public struct EntryPageModel {
    public struct Group: Identifiable {
        public var title: String
        public var rows: [CheckedRow]
        public var id: String { title }
    }

    public let act: String
    public let tone: Tone
    public let symbol: Symbols
    public let result: String
    /// The full time, and what it means.
    public let second: String
    /// Why it was refused or ended, in our own words.
    public let reason: String?
    /// The ID of the commit or tag that was signed here, to copy.
    public let signed: CheckedRow?
    public let groups: [Group]
    public let claims: [ClaimRow]
    public let relay: String
    public let rk: String
    /// The host key that the owner can still trust.
    public let unknownHostKey: String?

    /// `trusted`: the host keys that the owner trusts now.
    public init?(_ e: HistoryEntry, trusted: Set<String> = [], time: ListTime, words: DeviceWords = .iPhone) {
        guard let r = e.request else { return nil }
        act = r.done
        tone = CardText.tone(r.result)
        symbol = CardText.symbol(r.result)
        result = CardText.result(r.result)
        second = "\(time.exact(e.date))." + (Self.signedNothing(r.result) ? " Nothing was signed." : "")
        reason = r.reason.map(ShownText.oneLine)
        signed = r.signedRow
        // In a commit or a tag, the rows are what the owner signs, so who asked has a group of its own.
        let title = r.checkedTitle, whoAsked = CardText.checkedTitle(.unknown, words), from = r.from.map { [CheckedRow($0.label, $0.value.whole)] } ?? []
        let all = r.kind == .commit || r.kind == .tag ? [Group(title: whoAsked, rows: from), Group(title: title, rows: r.checked)]
            : [Group(title: title, rows: from + r.checked)]
        groups = all.filter { !$0.rows.isEmpty }
        claims = r.claims
        relay = r.relay
        rk = r.rk
        unknownHostKey = r.unknownHostKey.flatMap { trusted.contains($0) ? nil : $0 }
    }

    /// Only where the relay said how it ended, or where this device refused.
    static func signedNothing(_ r: HistoryEntry.Result) -> Bool {
        switch r {
        case .denied, .deniedOn, .expired, .refused: return true
        default: return false
        }
    }
}

extension ListTime {
    /// "Today, 09:20:14".
    public func exact(_ d: Date) -> String { "\(day(d)), \(CardText.exactClock(d, locale: locale, timeZone: calendar.timeZone))" }
}
