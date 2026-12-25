import CryptoKit
import XCTest
@testable import AgentSignCore

/// Hand-made git objects, also those that git would never write.
private struct Objects {
    var sha256 = false
    var all: [Data] = []

    /// Adds an object, and returns its hash.
    mutating func add(_ kind: String, _ content: Data) -> Data {
        let o = Data("\(kind) \(content.count)\0".utf8) + content
        if !all.contains(o) { all.append(o) }
        return sha256 ? Data(SHA256.hash(data: o)) : Data(Insecure.SHA1.hash(data: o))
    }

    static func entry(_ mode: String, _ name: String, _ id: Data) -> Data { Data("\(mode) \(name)\0".utf8) + id }
    mutating func tree(_ entries: [(String, String, Data)]) -> Data {
        add("tree", entries.reduce(Data()) { $0 + Self.entry($1.0, $1.1, $1.2) })
    }

    static func commit(_ tree: Data, _ parents: [Data] = []) -> Data {
        Data("tree \(tree.hex)\n\(parents.map { "parent \($0.hex)\n" }.joined())author A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nx\n".utf8)
    }

    func blob(_ n: UInt8) -> Data { Data(repeating: n, count: sha256 ? 32 : 20) }
    var field: String { all.reduce(Data(), +).base64EncodedString() }
    func check(_ payload: Data) -> ChangedFiles { CommitProof.check(payload: payload, objects: field) }
}

final class CommitProofTests: XCTestCase {
    private func file(_ path: String, _ old: ChangedFile.Kind?, _ new: ChangedFile.Kind?, content: Bool = true) -> ChangedFile {
        ChangedFile(path: Array(path.utf8), old: old, new: new, contentChanged: content)
    }

    /// A parent and a commit with one change of each kind.
    private func sample(sha256: Bool = false) -> (Objects, Data, [ChangedFile]) {
        var o = Objects(sha256: sha256)
        let b = o.blob
        let same = b(99) // a folder that is equal in both. Its object is not sent.
        let gone = o.tree([("100644", "x", b(1))])
        let oldSub = o.tree([("100644", "deep", b(1)), ("40000", "same", same)])
        let newSub = o.tree([("100644", "deep", b(2)), ("40000", "same", same)])
        let old = o.tree([
            ("100644", "a", b(1)), ("100644", "a.c", b(1)), ("40000", "gone", gone), ("100644", "kept", b(1)), ("100644", "link", b(1)),
            ("160000", "module", b(1)), ("100664", "oldmode", b(1)), ("100644", "script", b(1)), ("40000", "sub", oldSub), ("40000", "swap", gone),
        ])
        let new = o.tree([
            ("100644", "a.c", b(2)), ("40000", "a", gone), ("100644", "kept", b(1)), ("120000", "link", b(2)), ("160000", "module", b(2)),
            ("100644", "oldmode", b(1)), ("100755", "script", b(1)), ("40000", "sub", newSub), ("100644", "swap", b(3)),
        ])
        let parent = o.add("commit", Objects.commit(old))
        let list = [
            file("a", .file, nil), file("a.c", .file, .file), file("a/x", nil, .file), file("gone/x", .file, nil), file("link", .file, .link),
            file("module", .submodule, .submodule), file("script", .file, .executable, content: false), file("sub/deep", .file, .file),
            file("swap", nil, .file), file("swap/x", .file, nil),
        ]
        return (o, Objects.commit(new, [parent]), list)
    }

    func testEachKindOfChange() {
        for sha256 in [false, true] {
            var (o, payload, list) = sample(sha256: sha256)
            XCTAssertEqual(o.check(payload), .list(list))
            o.all.reverse() // the order of the objects does not matter
            XCTAssertEqual(o.check(payload), .list(list))
        }
        XCTAssertEqual(file("a", nil, .file).change, .added)
        XCTAssertEqual(file("a", .file, nil).change, .deleted)
        XCTAssertEqual(file("a", .file, .executable, content: false).change, .changed)
    }

    func testFirstCommitEmptyCommitAndMerge() {
        var o = Objects()
        let one = o.tree([("100644", "a", o.blob(1))])
        XCTAssertEqual(o.check(Objects.commit(one)), .list([file("a", nil, .file)]))
        let parent = o.add("commit", Objects.commit(one))
        // The tree is the same, so nobody needs it.
        o.all.removeFirst()
        XCTAssertEqual(o.check(Objects.commit(one, [parent])), .list([]))
        // A merge compares with the first parent. Nobody sends the second one.
        var m = Objects()
        let old = m.tree([("100644", "a", m.blob(1))]), new = m.tree([("100644", "a", m.blob(2))])
        let first = m.add("commit", Objects.commit(old))
        XCTAssertEqual(m.check(Objects.commit(new, [first, m.blob(9)])), .list([file("a", .file, .file)]))
        XCTAssertEqual(m.check(Objects.commit(new, [m.blob(9), first])), .mismatch)
        // All files go. The empty tree is an object like any other.
        var e = Objects()
        let full = e.tree([("100644", "a", e.blob(1))]), empty = e.tree([])
        XCTAssertEqual(empty.hex, "4b825dc642cb6eb9a060e54bf8d69288fbee4904")
        let last = e.add("commit", Objects.commit(full))
        XCTAssertEqual(e.check(Objects.commit(empty, [last])), .list([file("a", .file, nil)]))
    }

    func testNoList() {
        let (o, payload, _) = sample()
        XCTAssertEqual(CommitProof.check(payload: payload, objects: nil), .none(.notSent))
        XCTAssertEqual(CommitProof.check(payload: payload, objects: Data("too many".utf8).base64EncodedString()), .none(.tooMany))
        let tag = Data("object \(o.blob(1).hex)\ntype commit\ntag v1\n\nx\n".utf8)
        XCTAssertEqual(o.check(tag), .none(.notACommit))
        XCTAssertEqual(o.check(Data()), .none(.notACommit))
        for bad in ["", "%", "too many", Data("too many ".utf8).base64EncodedString(), Data("too man".utf8).base64EncodedString()] {
            XCTAssertEqual(CommitProof.check(payload: payload, objects: bad), .mismatch, bad)
        }
    }

    /// Any object that is not there, not needed, there twice, or not the one of its hash takes the whole list away.
    func testMissingAndExtraObjects() {
        let (o, payload, _) = sample()
        for i in o.all.indices {
            var less = o, twice = o
            less.all.remove(at: i)
            XCTAssertEqual(less.check(payload), .mismatch, "without object \(i)")
            twice.all.append(o.all[i])
            XCTAssertEqual(twice.check(payload), .mismatch, "object \(i) twice")
        }
        var extra = o
        _ = extra.tree([("100644", "unused", o.blob(1))])
        XCTAssertEqual(extra.check(payload), .mismatch)
        // The objects of another commit, and of the same one in the other hash.
        XCTAssertEqual(sample(sha256: true).0.check(payload), .mismatch)
        // A commit where a tree must be, and a tree where the parent must be.
        var kinds = Objects()
        let tree = kinds.tree([("100644", "a", kinds.blob(1))])
        let commit = kinds.add("commit", Objects.commit(tree))
        XCTAssertEqual(kinds.check(Objects.commit(commit)), .mismatch)
        XCTAssertEqual(kinds.check(Objects.commit(tree, [tree])), .mismatch)
    }

    /// No change of one byte, and no cut, gives a list.
    func testEveryChangedByteAndEveryCut() throws {
        let (o, payload, list) = sample()
        let good = try XCTUnwrap(Data(base64Encoded: o.field))
        func check(_ d: Data) -> ChangedFiles { CommitProof.check(payload: payload, objects: d.base64EncodedString()) }
        XCTAssertEqual(check(good), .list(list))
        for i in good.indices {
            for flip: UInt8 in [0x01, 0x20, 0x80] {
                var bad = good
                bad[i] ^= flip
                XCTAssertEqual(check(bad), .mismatch, "byte \(i) ^ \(flip)")
            }
            XCTAssertEqual(check(good.prefix(i)), .mismatch, "cut at \(i)")
        }
        for tail in [Data([0]), Data("\n".utf8), Data("tree 0\0".utf8)] { XCTAssertEqual(check(good + tail), .mismatch) }
    }

    func testObjectHeaders() {
        let b = Data(repeating: 1, count: 20), content = Objects.entry("100644", "a", b), n = content.count
        func check(_ head: String, _ body: Data? = nil) -> ChangedFiles {
            let object = Data(head.utf8) + (body ?? content)
            // The payload names the hash of these bytes, so only the form can be wrong.
            return CommitProof.check(payload: Objects.commit(Data(Insecure.SHA1.hash(data: object))), objects: object.base64EncodedString())
        }
        XCTAssertEqual(check("tree \(n)\0"), .list([file("a", nil, .file)]))
        for head in ["tree 0\(n)\0", "tree +\(n)\0", "tree  \(n)\0", "tree \(n) \0", "tree -1\0", "tree \0", "tree\0", "blob \(n)\0", "Tree \(n)\0",
                     "tree \(n)", "tree \(n + 1)\0", "tree \(n - 1)\0", "tree 99999999999999999999\0", "tree 9223372036854775807\0", "\0", ""] {
            XCTAssertEqual(check(head), .mismatch, head)
        }
    }

    /// The hash is right, but the tree is not one that git writes.
    func testBadTrees() {
        let b = Data(repeating: 1, count: 20)
        func check(_ content: Data) -> ChangedFiles {
            var o = Objects()
            let tree = o.add("tree", content)
            return o.check(Objects.commit(tree))
        }
        func tree(_ entries: (String, String)...) -> Data { entries.reduce(Data()) { $0 + Objects.entry($1.0, $1.1, b) } }
        XCTAssertEqual(check(tree(("100644", "a"), ("100644", "b"))), .list([file("a", nil, .file), file("b", nil, .file)]))
        for name in ["", ".", "..", "/", "/etc", "a/b", "a/", "../x"] { XCTAssertEqual(check(tree(("100644", name))), .mismatch, name) }
        for mode in ["", "0", "644", "0100644", "100600", "100645", "100666", "40755", "0040000", "120777", "160001", "1000000000", "10064x", " 100644"] {
            XCTAssertEqual(check(tree((mode, "a"))), .mismatch, mode)
        }
        let orders: [(String, Data)] = [
            ("not sorted", tree(("100644", "b"), ("100644", "a"))), ("twice", tree(("100644", "a"), ("100644", "a"))),
            ("twice, other mode", tree(("100644", "a"), ("100755", "a"))), ("folder before its place", tree(("40000", "a"), ("100644", "a.c"))),
            ("file after its place", tree(("100644", "a.c"), ("100644", "a"))), ("file and folder", tree(("100644", "a"), ("40000", "a"))),
            ("file and folder, apart", tree(("100644", "a"), ("100644", "a.c"), ("40000", "a"))),
        ]
        for (name, t) in orders { XCTAssertEqual(check(t), .mismatch, name) }
        let good = tree(("100644", "a"))
        for (name, t) in [("one byte more", good + Data([0])), ("one byte less", good.dropLast()), ("garbage", good + Data("garbage".utf8)),
                          ("an entry with no hash", good + Data("100644 b\0".utf8)), ("no name", good + Data("100644".utf8))] {
            XCTAssertEqual(check(Data(t)), .mismatch, name)
        }
    }

    /// A name can hold what does not show. The bytes stay, and the shown path marks them.
    func testNamesWithHiddenCharacters() {
        var o = Objects()
        let b = o.blob(1)
        let content = Objects.entry("100644", "a\nb\tc\u{1B}[2J\u{202E}", b) + Data("100644 b\u{0}".utf8) + b + Data("100644 ".utf8) + Data([0xFF, 0x41, 0]) + b
        let tree = o.add("tree", content)
        guard case .list(let files) = o.check(Objects.commit(tree)) else { return XCTFail("no list") }
        XCTAssertEqual(files.map(\.shownPath), ["a\u{FFFD}b\u{FFFD}c\u{FFFD}[2J\u{FFFD}", "b", "\u{FFFD}A"])
        XCTAssertEqual(files.last?.path, [0xFF, 0x41])
        let long = String(repeating: "x", count: 3000)
        XCTAssertEqual(file("d  e/" + long, nil, .file).shownPath, "d  e/" + long)
    }

    func testBadCommits() {
        var o = Objects()
        let id = o.tree([("100644", "a", o.blob(1))]).hex, long = String(repeating: "a", count: 64)
        for text in ["tree \(id)", "tree \(id.uppercased())\n", "tree \(id.dropLast())\n", "tree  \(id)\n", "tree \(id)\nparent \(id)", "tree \(id)\nparent x\n",
                     "tree \(id)\nparent \(long)\nauthor", "tree \(long)\nparent \(id)\nauthor"] {
            XCTAssertNil(CommitHead(Data(text.utf8)), text)
            XCTAssertEqual(o.check(Data(text.utf8)), .mismatch, text)
        }
        let two = CommitHead(Data("tree \(id)\nparent \(id)\nparent \(id.reversed().map(String.init).joined())\nauthor A\nparent \(id)\n".utf8))
        XCTAssertEqual(two?.tree, id)
        XCTAssertEqual(two?.parents.count, 2)
        // A parent whose text is not a commit.
        for text in ["", "tree x\n", "author A\ntree \(id)\n", "tree \(long)\n"] {
            var p = o
            let parent = p.add("commit", Data(text.utf8))
            XCTAssertEqual(p.check(Objects.commit(p.blob(7), [parent])), .mismatch, text)
        }
    }

    // MARK: Limits

    func testCountOfChanges() {
        func root(_ n: Int, folder: Bool = false) -> ChangedFiles {
            var o = Objects()
            var t = o.tree((0..<n).map { ("100644", String(format: "%05d", $0), o.blob(1)) })
            if folder { t = o.tree([("40000", "d", t)]) }
            return o.check(Objects.commit(t))
        }
        guard case .list(let files) = root(2000) else { return XCTFail("no list") }
        XCTAssertEqual(files.count, 2000)
        XCTAssertEqual(root(2001), .none(.tooMany))
        XCTAssertEqual(root(2000, folder: true), .none(.tooMany)) // the folder counts too
    }

    func testSizeOfObjects() {
        let junk = { (n: Int) in CommitProof.check(payload: Objects.commit(Data(count: 20)), objects: Data(count: n).base64EncodedString()) }
        XCTAssertEqual(junk(CommitProof.maxObjects), .mismatch)
        XCTAssertEqual(junk(CommitProof.maxObjects + 3), .none(.tooMany))
        XCTAssertEqual(CommitProof.maxObjects, 512 * 1024)
    }

    /// Small objects that mean a lot of work: each must end soon, and with no list.
    func testBombs() {
        let start = Date()
        // Deep: each folder holds the next one.
        var deep = Objects()
        var t = deep.tree([("100644", "f", deep.blob(1))])
        for _ in 0..<1500 { t = deep.tree([("40000", "d", t)]) }
        guard case .list(let files) = deep.check(Objects.commit(t)) else { return XCTFail("no list") }
        XCTAssertEqual(files.map(\.path.count), [3001])
        for _ in 0..<1000 { t = deep.tree([("40000", "d", t)]) }
        XCTAssertEqual(deep.check(Objects.commit(t)), .none(.tooMany))
        // A long path.
        var long = Objects()
        t = long.tree([("100644", "f", long.blob(1))])
        for _ in 0..<5 { t = long.tree([("40000", String(repeating: "d", count: 1000), t)]) }
        XCTAssertEqual(long.check(Objects.commit(t)), .none(.tooMany))
        // Wide: 10 folders in each, all the same one. The last one is empty, so there is never a file.
        var wide = Objects()
        t = wide.tree([])
        for _ in 0..<30 { t = wide.tree((0..<10).map { ("40000", "\($0)", t) }) }
        XCTAssertEqual(wide.check(Objects.commit(t)), .none(.tooMany))
        // A large pair of folders that differs in one file, at many places.
        var pair = Objects()
        let entries = (0..<4000).map { ("100644", String(format: "%05d", $0), pair.blob(1)) }
        let a = pair.tree(entries), b = pair.tree(entries.dropLast() + [("100644", "99999", pair.blob(2))])
        let names = (0..<600).map { String(format: "%03d", $0) }
        let old = pair.tree(names.map { ("40000", $0, a) }), new = pair.tree(names.map { ("40000", $0, b) })
        let parent = pair.add("commit", Objects.commit(old))
        XCTAssertEqual(pair.check(Objects.commit(new, [parent])), .none(.tooMany))
        XCTAssertLessThan(Date().timeIntervalSince(start), 20)
    }

    // MARK: The ID

    /// Signed commits and tags that real git made, with ssh-keygen and a key that nobody has any more.
    func testIDsOfRealGit() throws {
        let key = try XCTUnwrap(Data(base64Encoded:
            "AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBF9r/ruxwIhHdFp/vd5di6C9ZlHy5GTAHzZNnTU9uVOKz77xzuoF5D5ysT8mAq3QoKfzD9M4jRzYo0xgtGZdqio="))
        func commit(_ tree: String) -> String { "tree \(tree)\nauthor A <a@b> 1797465600 +0000\ncommitter A <a@b> 1797465600 +0000\n\nx\n" }
        func tag(_ id: String) -> String { "object \(id)\ntype commit\ntag v1\ntagger A <a@b> 1797465600 +0000\n\nt\n" }
        let commit1 = "e9eaf3d72bc0bfdb479a7a456da1318b90c20a45", commit256 = "1fdba88602c8ba0410f7fd0d29f353a04eab798998f10144b734ace391b72dda"
        for (payload, signature, id) in [
            (commit("4b825dc642cb6eb9a060e54bf8d69288fbee4904"),
             "AAAAIGu+LSF2JqirHP9ti16pad+feNCNs4woF/ORhZIVrsIYAAAAIHNYSIeXVfeWqrr2FOnS1JhbogJkiHYv2HsAmiwA1oBt", commit1),
            (tag(commit1), "AAAAICyOzZwZqhKF/iDhMKZjV7QefMZ5g3lTzu4hCvrpMytyAAAAIGP9HoqR/DlG2uxYNeIIRxdhsRNb56jVAlb8S2+e/yAw",
             "d3fa6723e0a48862769e3ba1c14cf4185709412a"),
            (commit("6ef19b41225c5369f1c104d45d8d85efa9b057b53b14b4b9b939dd74decc5321"),
             "AAAAIQCjnQqf+9oZ4ZB/58QMZbumvd3m7AiQcCkOPygIFVT6RgAAACEA/lmRCmbzZPxB+ubJ5zmBTyKpA4t0JcIIFALXkdcILcU=", commit256),
            (tag(commit256), "AAAAIFfqCe2FrS1ax6E54pfkZy+7GWlpuGFRuqPjdMtEXdEXAAAAICXK0kgLD/v3DVLHpWg34Ws36KabHmahkdFcGHzPwTeL",
             "cee2e6b279afbe75846fe70e768b04ce29f27bb2ea6ac1f6ffcbd7509f468d8c"),
        ] {
            var blob = SSHWriter()
            blob.string("ecdsa-sha2-nistp256")
            blob.string(try XCTUnwrap(Data(base64Encoded: signature)))
            XCTAssertEqual(GitObjectID.signed(payload: Data(payload.utf8), publicKey: key, signature: blob.data), id)
        }
    }

    func testRefusesWhatGitWouldNotSign() {
        let key = Data("key".utf8), sig = Data("sig".utf8), id = String(repeating: "a", count: 40)
        let good = "tree \(id)\nauthor A <a@b> 1 +0000\ncommitter A <a@b> 1 +0000\n\nx\n"
        XCTAssertEqual(GitObjectID.signed(payload: Data(good.utf8), publicKey: key, signature: sig)?.count, 40)
        for bad in ["", "x", good.replacingOccurrences(of: "\n\n", with: "\n"), good + "\0"] {
            XCTAssertNil(GitObjectID.signed(payload: Data(bad.utf8), publicKey: key, signature: sig), bad)
        }
    }

    /// Lines of 70 characters, also when the last one is full.
    func testArmorLines() throws {
        for n in 0..<120 {
            let text = String(decoding: GitObjectID.armor(publicKey: Data("key".utf8), signature: Data(repeating: 1, count: n)), as: UTF8.self)
            var lines = text.components(separatedBy: "\n")
            XCTAssertEqual(lines.removeLast(), "")
            XCTAssertEqual(lines.removeFirst(), "-----BEGIN SSH SIGNATURE-----")
            XCTAssertEqual(lines.removeLast(), "-----END SSH SIGNATURE-----")
            XCTAssertTrue(lines.dropLast().allSatisfy { $0.count == 70 })
            XCTAssertTrue((1...70).contains(try XCTUnwrap(lines.last).count))
            XCTAssertNotNil(Data(base64Encoded: lines.joined()))
        }
    }
}
