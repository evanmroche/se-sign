import CryptoKit
import Foundation

/// The files that a commit changes, found on this device (design: "The files that a commit changes").
public enum ChangedFiles: Equatable, Sendable {
    /// Every object on the way from the signed text to these files has the right hash. Sorted by
    /// path, as git does. Empty: the commit changes no file.
    case list([ChangedFile])
    case none(NoListReason)
    /// An object is missing, broken, there twice, or not needed. Nothing of it may show.
    case mismatch
}

public enum NoListReason: Equatable, Sendable {
    /// The git wrapper sent no objects.
    case notSent
    /// The commit is over a limit, or the wrapper says so.
    case tooMany
    /// The payload is not a commit, such as a tag.
    case notACommit
}

public struct ChangedFile: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case file, executable, link, submodule }
    public enum Change: Equatable, Sendable { case added, changed, deleted }

    /// The path in the repo, as the bytes that git has. The agent chose them, and they need not be
    /// UTF-8. Never draw them: use `shownPath`.
    public let path: [UInt8]
    /// What it was in the first parent, and what it is in the commit. Not both nil.
    public let old: Kind?, new: Kind?
    /// False when only the kind changed, such as a file that is now executable.
    public let contentChanged: Bool

    public var change: Change { old == nil ? .added : new == nil ? .deleted : .changed }
    /// The whole path on one line. A character that does not show, a line break, a tab, and a byte
    /// that is not UTF-8 show as U+FFFD.
    public var shownPath: String { ShownText.clean(String(decoding: path, as: UTF8.self), max: .max) }
}

/// The start of a commit object: its tree and its parents, as hex IDs of one length.
public struct CommitHead: Equatable, Sendable {
    public let tree: String
    /// The first one is the one that `CommitProof` compares with. Empty for a first commit.
    public let parents: [String]

    /// Reads only the lines `tree` and `parent`, which git puts first. Nil for anything else.
    public init?(_ commit: Data) { self.init([UInt8](commit)[...]) }

    init?(_ commit: ArraySlice<UInt8>) {
        var rest = commit
        /// The value of the next line, if it has this name.
        func next(_ name: String) -> String? {
            guard rest.starts(with: name.utf8) else { return nil }
            guard let end = rest.firstIndex(of: UInt8(ascii: "\n")) else { return "" }
            defer { rest = rest[(end + 1)...] }
            return String(decoding: rest[(rest.startIndex + name.utf8.count)..<end], as: UTF8.self)
        }
        guard let tree = next("tree "), GitObject.isHash(tree) else { return nil }
        var parents: [String] = []
        while let parent = next("parent ") {
            guard GitObject.isHash(parent), parent.utf8.count == tree.utf8.count else { return nil }
            parents.append(parent)
        }
        self.tree = tree
        self.parents = parents
    }
}

public enum CommitProof {
    static let maxObjects = 512 << 10
    static let maxChanges = 2000
    /// One folder can stand at many places, so a few small objects can mean a lot of work.
    static let maxEntriesRead = 100_000
    static let maxPath = 4096
    static let tooMany = Array("too many".utf8)

    /// The SHA-512 of the payload, in hex: the hash in the data that the key signs.
    public static func signedHash(_ payload: Data) -> String { Data(SHA512.hash(data: payload)).hex }

    /// Finds the files that the commit in `payload` changes. `objects` is the field of the Request.
    /// Call it only for a payload whose SHA-512 is the one in the data to sign.
    public static func check(payload: Data, objects: String?) -> ChangedFiles {
        guard payload.starts(with: "tree ".utf8) else { return .none(.notACommit) }
        guard let commit = CommitHead(payload) else { return .mismatch }
        guard let objects else { return .none(.notSent) }
        guard objects.utf8.count <= (maxObjects + 2) / 3 * 4 else { return .none(.tooMany) }
        guard let bytes = Data(base64Encoded: objects).map([UInt8].init) else { return .mismatch }
        guard bytes != tooMany else { return .none(.tooMany) }
        do {
            var walk = try Walk(bytes, sha256: commit.tree.utf8.count == 64)
            return .list(try walk.files(commit))
        } catch Failure.tooMany {
            return .none(.tooMany)
        } catch {
            return .mismatch
        }
    }

    private enum Failure: Error { case tooMany, mismatch }

    /// The objects by their hash, and the walk from a commit to its changed files.
    private struct Walk {
        typealias ID = ArraySlice<UInt8>
        private enum Kind { case commit, tree }
        private var objects: [ID: (kind: Kind, content: ArraySlice<UInt8>)] = [:]
        /// The objects that the walk read. All must be needed in the end.
        private var used: Set<ID> = []
        private var trees: [ID: [Entry]] = [:]
        private let idLength: Int

        /// Splits the bytes into objects, each as "<type> <length>\0<content>", and hashes each one.
        /// What git hashes is exactly this form, so no other reading of the bytes has the same hash.
        init(_ bytes: [UInt8], sha256: Bool) throws {
            idLength = sha256 ? 32 : 20
            var rest = bytes[...]
            while !rest.isEmpty {
                guard let zero = rest.prefix(16).firstIndex(of: 0) else { throw Failure.mismatch }
                let head = rest[..<zero], kind: Kind
                if head.starts(with: "commit ".utf8) { kind = .commit }
                else if head.starts(with: "tree ".utf8) { kind = .tree }
                else { throw Failure.mismatch }
                let digits = String(decoding: head.drop { $0 != UInt8(ascii: " ") }.dropFirst(), as: UTF8.self)
                // The number written again must be the same text: no sign, no zero in front.
                guard let length = Int(digits), length >= 0, String(length) == digits,
                      length <= rest.endIndex - zero - 1 else { throw Failure.mismatch }
                let end = zero + 1 + length
                let object = rest[..<end]
                let id = sha256 ? Array(SHA256.hash(data: object)) : Array(Insecure.SHA1.hash(data: object))
                guard objects.updateValue((kind, rest[(zero + 1)..<end]), forKey: id[...]) == nil else { throw Failure.mismatch }
                rest = rest[end...]
            }
        }

        private mutating func object(_ id: ID, _ kind: Kind) throws -> ArraySlice<UInt8> {
            guard let o = objects[id], o.kind == kind else { throw Failure.mismatch }
            used.insert(id)
            return o.content
        }

        mutating func files(_ commit: CommitHead) throws -> [ChangedFile] {
            var old: ID?
            if let parent = commit.parents.first {
                guard let head = CommitHead(try object(Self.id(parent), .commit)), head.tree.utf8.count == commit.tree.utf8.count
                else { throw Failure.mismatch }
                old = Self.id(head.tree)
            }
            let files = try compare(old, Self.id(commit.tree))
            guard used.count == objects.count else { throw Failure.mismatch }
            return files.sorted { $0.path.lexicographicallyPrecedes($1.path) }
        }

        private static func id(_ hex: String) -> ID { [UInt8](Data(hex: hex) ?? Data())[...] }

        /// Compares two trees and every tree under them that differs. A list of open work in place of
        /// recursion: deep folders must not use up the stack.
        private mutating func compare(_ old: ID?, _ new: ID?) throws -> [ChangedFile] {
            var files: [ChangedFile] = []
            var open: [(old: ID?, new: ID?, path: [UInt8])] = [(old, new, [])]
            var changes = 0, read = 0
            while let next = open.popLast() {
                guard next.old != next.new else { continue }
                let a = try next.old.map { try tree($0) } ?? [], b = try next.new.map { try tree($0) } ?? []
                read += a.count + b.count
                guard read <= maxEntriesRead else { throw Failure.tooMany }
                // Both are in the order of git, so one pass finds the pairs. A file and a folder with
                // one name are two entries.
                var i = 0, j = 0
                while i < a.count || j < b.count {
                    var x: Entry?, y: Entry?
                    if j == b.count || (i < a.count && a[i].isBefore(b[j])) { x = a[i] }
                    else if i == a.count || b[j].isBefore(a[i]) { y = b[j] }
                    else { (x, y) = (a[i], b[j]) }
                    if x != nil { i += 1 }
                    if y != nil { j += 1 }
                    guard x?.kind != y?.kind || x?.id != y?.id, let some = y ?? x else { continue }
                    changes += 1
                    let path = next.path + some.name
                    guard changes <= maxChanges, path.count <= maxPath else { throw Failure.tooMany }
                    if some.isFolder {
                        open.append((x?.id, y?.id, path + [UInt8(ascii: "/")]))
                    } else {
                        files.append(ChangedFile(path: path, old: x?.kind, new: y?.kind, contentChanged: x?.id != y?.id))
                    }
                }
            }
            return files
        }

        private struct Entry {
            var name: ArraySlice<UInt8>
            /// Nil: a folder.
            var kind: ChangedFile.Kind?
            var id: ID
            var isFolder: Bool { kind == nil }

            /// The order of git: by bytes, and a folder as if its name ended with a slash.
            func isBefore(_ o: Entry) -> Bool {
                let n = min(name.count, o.name.count)
                for (x, y) in zip(name, o.name) where x != y { return x < y }
                func next(_ e: Entry) -> UInt8 {
                    e.name.count > n ? e.name[e.name.startIndex + n] : e.isFolder ? UInt8(ascii: "/") : 0
                }
                return next(self) < next(o)
            }
        }

        /// The modes that git writes, and two that old versions wrote. git reads those as the usual ones.
        private static let modes: [String: ChangedFile.Kind?] = [
            "40000": nil, "040000": nil, "100644": .file, "100664": .file, "100755": .executable,
            "120000": .link, "160000": .submodule,
        ]

        /// Reads a tree object: "<octal mode> <name>\0<hash>" for each entry, and nothing else.
        private mutating func tree(_ id: ID) throws -> [Entry] {
            if let t = trees[id] { return t }
            var rest = try object(id, .tree), entries: [Entry] = [], files: Set<ArraySlice<UInt8>> = []
            while !rest.isEmpty {
                guard let space = rest.prefix(7).firstIndex(of: UInt8(ascii: " ")),
                      let kind = Self.modes[String(decoding: rest[..<space], as: UTF8.self)],
                      let zero = rest[space...].firstIndex(of: 0), rest.endIndex - zero > idLength else { throw Failure.mismatch }
                let name = rest[(space + 1)..<zero], end = zero + 1 + idLength
                guard !name.isEmpty, !name.elementsEqual(".".utf8), !name.elementsEqual("..".utf8),
                      !name.contains(UInt8(ascii: "/")) else { throw Failure.mismatch }
                let entry = Entry(name: name, kind: kind, id: rest[(zero + 1)..<end])
                // Sorted, so nothing is there twice. Only a file and a folder can still share a name,
                // and the file comes first.
                if let last = entries.last, !last.isBefore(entry) { throw Failure.mismatch }
                if entry.isFolder ? files.contains(name) : !files.insert(name).inserted { throw Failure.mismatch }
                entries.append(entry)
                rest = rest[end...]
            }
            trees[id] = entries
            return entries
        }
    }
}
