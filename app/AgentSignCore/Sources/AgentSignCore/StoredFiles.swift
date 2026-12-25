import Foundation

/// An advisory lock (flock) on a file. It keeps two processes, or two threads, from losing each
/// other's change in a read-modify-write. Never nest it: a second lock on the same file waits for
/// the first. Hold it only for the change itself: iOS ends an app that sleeps with a lock in its
/// App Group.
enum FileLock {
    static func with<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        let path = url.path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw KeyError("cannot open \(path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw KeyError("cannot lock \(path): \(String(cString: strerror(errno)))") }
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}

/// The history of this device: one JSON array, the oldest entry first. The app, its extensions, the
/// desk and its command line can all write it.
public struct HistoryFile: Sendable {
    public static let max = 500
    let url: URL

    public init(_ url: URL) { self.url = url }

    private struct Row: Decodable {
        let entry: HistoryEntry?
        init(from d: Decoder) { entry = try? HistoryEntry(from: d) }
    }

    /// Newest first. An entry that this version cannot read is left out, and stays in the file.
    public func entries() -> [HistoryEntry] {
        guard let d = try? Data(contentsOf: url), let rows = try? JSONDecoder().decode([Row].self, from: d) else { return [] }
        return rows.reversed().compactMap(\.entry)
    }

    /// Changes with each write. Nil: there is no file.
    public var stamp: Date? { (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }

    /// Adds entries, the oldest first. Many equal ends of one relay in a minute become one line with a
    /// count. Past the limit the oldest go, and those with a signature of this device go last: a relay must
    /// not push them out with bad requests. A file that is no history moves aside. One that cannot be read now, as before the first unlock, throws.
    public func add(_ new: [HistoryEntry]) throws {
        guard !new.isEmpty else { return }
        try FileLock.with(url.deletingPathExtension().appendingPathExtension("lock")) {
            var rows: [Any] = []
            if FileManager.default.fileExists(atPath: url.path) {
                if let old = try? JSONSerialization.jsonObject(with: try Data(contentsOf: url)) as? [Any] {
                    rows = old
                } else {
                    _ = try Data(contentsOf: url)
                    let aside = url.appendingPathExtension("damaged")
                    try? FileManager.default.removeItem(at: aside)
                    try FileManager.default.moveItem(at: url, to: aside)
                }
            }
            // An entry of a later version has no `entry` here, and stays as it is.
            let read = try JSONDecoder().decode([Row].self, from: JSONSerialization.data(withJSONObject: rows)).map(\.entry)
            var all = zip(rows, read).map { (raw: $0, entry: $1) }
            for e in new {
                if let i = all.lastIndex(where: { $0.entry?.counting(e) != nil }), let one = all[i].entry?.counting(e) {
                    all[i] = (try Self.raw(one), one)
                } else {
                    all.append((try Self.raw(e), e))
                }
            }
            var extra = all.count - Self.max
            for signed in [false, true] {
                all = all.filter {
                    guard extra > 0, ($0.entry?.hasSignature == true) == signed else { return true }
                    extra -= 1
                    return false
                }
            }
            try JSONSerialization.data(withJSONObject: all.map(\.raw), options: .withoutEscapingSlashes).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

private extension HistoryFile {
    static func raw(_ e: HistoryEntry) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(e)) }
}

public extension CardText {
    /// The history as text, for `Export` and `Share`. Reported details stay under their own title.
    static func export(_ entries: [HistoryEntry], withKey: Bool = false, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return entries.map { e in
            let words = history(e, withKey: withKey)
            // An old line has its own time.
            if case .oldLine = e.content { return words.title + "\n" }
            var lines = ["\(f.string(from: e.date)) \(words.title)"]
            if let s = words.second { lines.append("  " + s) }
            if case .request(let r) = e.content {
                if let why = r.reason { lines.append("  Reason: \(ShownText.oneLine(why))") }
                if let id = r.signedRow { lines.append("  \(id.label): \(id.value.whole)") }
                if let from = r.from { lines.append("  \(from.label): \(from.value.whole)") }
                if !r.checked.isEmpty { lines.append("  \(r.checkedTitle)") }
                lines += r.checked.map { "    \($0.label): \($0.value.whole)" }
                if !r.claims.isEmpty { lines.append("  \(claimsTitle)") }
                lines += r.claims.map { "    \($0.label): \($0.text)" }
            }
            return lines.joined(separator: "\n") + "\n"
        }.joined(separator: "\n")
    }
}
