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

    /// Newest first. An entry that this version cannot read is left out, and stays in the file.
    public func entries() -> [HistoryEntry] {
        struct Row: Decodable {
            let entry: HistoryEntry?
            init(from d: Decoder) { entry = try? HistoryEntry(from: d) }
        }
        guard let d = try? Data(contentsOf: url), let rows = try? JSONDecoder().decode([Row].self, from: d) else { return [] }
        return rows.reversed().compactMap(\.entry)
    }

    /// Changes with each write. Nil: there is no file.
    public var stamp: Date? { (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }

    /// Adds entries, the oldest first, and drops the oldest ones past the limit. A file that is no
    /// history moves aside. One that cannot be read now, as before the first unlock, throws.
    public func add(_ new: [HistoryEntry]) throws {
        guard !new.isEmpty else { return }
        let added = try JSONSerialization.jsonObject(with: JSONEncoder().encode(new)) as? [Any] ?? []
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
            let kept = Array((rows + added).suffix(Self.max))
            try JSONSerialization.data(withJSONObject: kept, options: .withoutEscapingSlashes).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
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
                if !r.claims.isEmpty { lines.append("  \(claimsTitle). \(claimsLine(r.relay))") }
                lines += r.claims.filter { $0.label != Origin.steps }.map { "    \($0.label): \($0.value.text)" }
            }
            return lines.joined(separator: "\n") + "\n"
        }.joined(separator: "\n")
    }
}
