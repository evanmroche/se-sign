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

    /// The most characters of a path that the card shows at once. A shorter one is never cut: the folder can be
    /// the important part, such as `.github/workflows/`.
    static let maxPath = 200
    public var isCut: Bool { path.count > Self.maxPath }

    /// The folder and the name as the card first draws them. A cut one always has the first folder and the name.
    var shown: (folder: String, name: String) {
        guard isCut else { return (folder, name) }
        let first = folder.prefix { $0 != "/" }
        return (folder.isEmpty ? "" : Self.short(String(first), max: 60) + (folder.count > first.count + 1 ? "/…/" : "/"), Self.short(name, max: 120))
    }

    /// For drawing only. Each part of the path keeps its place from left to right, whatever its letters are, and a
    /// line breaks after a slash first.
    static func drawn(_ s: String) -> String {
        let isPlain = s.utf8.allSatisfy { $0 < 0x80 }
        return s.split(separator: "/", omittingEmptySubsequences: false).map { part in
            let p = LongText.breakable(String(part), over: 20)
            return isPlain || part.isEmpty ? p : "\u{2066}\(p)\u{2069}"
        }.joined(separator: "/\u{200B}")
    }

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
