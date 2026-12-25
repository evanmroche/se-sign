// The desk needs it for the sample request of the setup, also in a release.
#if os(macOS) || (DEBUG && targetEnvironment(simulator))
import CryptoKit
import Foundation

/// The git objects of an invented commit, made from two lists of files. They pass the real check.
struct SampleChange {
    /// The number stands for the content.
    enum File: Equatable { case file(UInt8), executable(UInt8), link(UInt8) }

    /// The ID of the new tree, and of the first parent. Nil: a first commit.
    let tree: String, parent: String?
    /// The field `objects` of the request.
    let objects: String

    init(old: [String: File]?, new: [String: File]) {
        var sent: [Data] = []
        let a = old.map(Folder.init), b = Folder(new)
        Self.send(a, b, &sent)
        if let a {
            let who = "Ada Lovelace <ada@example.com> 1800000000 +0000"
            let commit = Self.object("commit", Data("tree \(a.id.hex)\nauthor \(who)\ncommitter \(who)\n\nBefore\n".utf8))
            sent.append(commit)
            parent = Self.hash(commit).hex
        } else {
            parent = nil
        }
        tree = b.id.hex
        objects = sent.reduce(Data(), +).base64EncodedString()
    }

    private static func object(_ kind: String, _ content: Data) -> Data { Data("\(kind) \(content.count)\0".utf8) + content }
    private static func hash(_ object: Data) -> Data { Data(Insecure.SHA1.hash(data: object)) }

    /// Only the folders that differ, as the git helper does.
    private static func send(_ a: Folder?, _ b: Folder?, _ out: inout [Data]) {
        guard a?.id != b?.id else { return }
        for f in [a, b].compactMap({ $0 }) where !out.contains(f.object) { out.append(f.object) }
        for name in Set((a?.folders ?? [:]).keys).union((b?.folders ?? [:]).keys).sorted() { send(a?.folders[name], b?.folders[name], &out) }
    }

    private struct Folder {
        var folders: [String: Folder] = [:]
        let object: Data
        var id: Data { SampleChange.hash(object) }

        init(_ files: [String: File]) {
            var entries: [(order: [UInt8], data: Data)] = [], inside: [String: [String: File]] = [:]
            func add(_ mode: String, _ name: String, _ id: Data) {
                entries.append((Array((name + (mode == "40000" ? "/" : "")).utf8), Data("\(mode) \(name)\0".utf8) + id))
            }
            for (path, file) in files {
                if let slash = path.firstIndex(of: "/") {
                    inside[String(path[..<slash]), default: [:]][String(path[path.index(after: slash)...])] = file
                    continue
                }
                switch file {
                case .file(let n): add("100644", path, Data(repeating: n, count: 20))
                case .executable(let n): add("100755", path, Data(repeating: n, count: 20))
                case .link(let n): add("120000", path, Data(repeating: n, count: 20))
                }
            }
            for (name, files) in inside {
                let f = Folder(files)
                folders[name] = f
                add("40000", name, f.id)
            }
            // The order of git: a folder counts as if its name ended with a slash.
            entries.sort { $0.order.lexicographicallyPrecedes($1.order) }
            object = SampleChange.object("tree", entries.reduce(Data()) { $0 + $1.data })
        }
    }
}
#endif
