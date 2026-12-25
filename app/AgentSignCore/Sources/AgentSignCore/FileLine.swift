import CryptoKit
import Foundation

/// One changed file of a commit, ready to draw. The agent chose the path, so it is content.
public struct FileLine: Equatable, Sendable {
    /// The path with its last part apart: the name of the file must always show.
    public let folder: String, name: String
    /// "Added", "Now executable".
    public let word: String
    public let symbol: Symbols

    public var path: String { folder + name }
    public var spoken: String { "\(word), \(path)" }

    public init(_ f: ChangedFile) {
        let path = f.shownPath, end = path.lastIndex(of: "/").map(path.index(after:)) ?? path.startIndex
        folder = String(path[..<end])
        name = String(path[end...])
        (word, symbol) = Self.look(f)
    }

    /// The text of a long name or folder, cut in the middle: both ends tell files apart.
    static func short(_ s: String, max: Int) -> String {
        guard s.count > max else { return s }
        let end = (max - 1) / 2
        return "\(s.prefix(max - 1 - end))…\(s.suffix(end))"
    }

    /// The path in at most about `max` characters. The folder loses its middle first.
    func short(_ max: Int) -> String {
        guard path.count > max else { return path }
        let room = max - name.count
        return room >= 12 ? Self.short(folder, max: room) + name : (folder.isEmpty ? "" : "…/") + Self.short(name, max: max)
    }

    /// The path on one line, from the whole one to ever shorter ones.
    var forms: [(folder: String, name: String)] {
        let start = folder.isEmpty ? "" : "…/"
        return [(folder, name)] + [44, 34, 26, 18, 12].filter { $0 < folder.count }.map { (Self.short(folder, max: $0), name) }
            + [(start, name)] + [44, 36, 30, 24, 18, 12].filter { $0 < name.count }.map { (start, Self.short(name, max: $0)) }
    }

    /// For drawing only: a letter that is written from right to left must not move the other parts.
    static func drawn(_ s: String) -> String { s.utf8.allSatisfy { $0 < 0x80 } ? s : "\u{200E}\u{2068}\(s)\u{2069}" }

    /// Every fact that git signs about the file, in words. A file that can now run says so.
    private static func look(_ f: ChangedFile) -> (String, Symbols) {
        guard let new = f.new else { return ("Deleted", .deletedFile) }
        guard let old = f.old else {
            switch new {
            case .file: return ("Added", .addedFile)
            case .executable: return ("Added, executable", .executable)
            case .link: return ("Added link", .link)
            case .submodule: return ("Added submodule", .submodule)
            }
        }
        if old == new {
            switch new {
            case .file, .executable: return ("Changed", .changedFile)
            case .link: return ("Changed link", .link)
            case .submodule: return ("Changed submodule", .submodule)
            }
        }
        let also = f.contentChanged ? "Changed, now " : "Now "
        switch new {
        case .executable: return (also + "executable", .executable)
        case .link: return ("Now a link", .link)
        case .submodule: return ("Now a submodule", .submodule)
        case .file: return old == .executable ? (f.contentChanged ? "Changed, not executable now" : "Not executable now", .changedFile) : ("Now a file", .changedFile)
        }
    }
}

/// The changed files of a commit, as the card shows them.
public enum FileList: Equatable, Sendable {
    case files([FileLine])
    case none(NoListReason)
    case mismatch

    init(_ c: ChangedFiles) {
        switch c {
        case .list(let l): self = .files(l.map(FileLine.init))
        case .none(let why): self = .none(why)
        case .mismatch: self = .mismatch
        }
    }

    /// The lists read these last. The same request is reviewed again at each refresh, and the proof
    /// is the slow part of it.
    private static let known: NSCache<NSData, Box> = {
        let c = NSCache<NSData, Box>()
        c.countLimit = 16
        return c
    }()

    private final class Box {
        let list: FileList
        init(_ l: FileList) { list = l }
    }

    /// `hash`: the SHA-512 of the payload, which the check compared with the data to sign.
    static func of(_ payload: Data, hash: Data, objects: String?) -> FileList {
        var h = SHA256()
        h.update(data: hash)
        h.update(data: Data([objects == nil ? 0 : 1]))
        if let objects { h.update(data: Data(objects.utf8)) }
        let key = Data(h.finalize()) as NSData
        if let box = known.object(forKey: key) { return box.list }
        let list = FileList(CommitProof.check(payload: payload, objects: objects))
        known.setObject(Box(list), forKey: key)
        return list
    }
}
