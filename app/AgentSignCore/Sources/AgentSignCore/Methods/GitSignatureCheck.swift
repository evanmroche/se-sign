import CryptoKit
import Foundation

/// Method `git`: an `sshsig` signature in the `git` namespace, over a payload the phone hashes
/// and shows itself (design: "The checks", git signature).
public struct GitSignatureCheck: RequestCheck {
    /// "git" for the phone's key, "yk-git" for the YubiKey on the desk signer.
    public init(keyName: String = "git") { self.keyName = keyName }
    public let keyName: String
    public let kindLabel = "GIT SIGNATURE"
    public let icon = "signature"
    public let verb = "Sign commit"
    public let kind = RequestKind.commit

    public func check(_ review: inout Review, request r: SignRequest, data: Data, context c: CheckContext) {
        // 1. The data must be an sshsig signed-data blob.
        guard let sig = SSHSig(data) else { return review.refuse(.notSignature) }
        // 2. Only git signatures, hashed with SHA-512.
        guard sig.namespace == "git" else { return review.refuse(.namespace(ShownText.clean(sig.namespace, max: 64))) }
        guard sig.hashAlgorithm == "sha512" else { return review.refuse(.hash(ShownText.clean(sig.hashAlgorithm, max: 64))) }
        // 3. The payload must hash to exactly what the phone is asked to sign.
        guard let p = r.payload, let payload = Data(base64Encoded: p) else { return review.refuse(.noPayload) }
        guard Data(SHA512.hash(data: payload)) == sig.hash else { return review.refuse(.payloadMismatch) }
        // 4. Show the commit (or tag) that the hash covers.
        guard let obj = GitObject(payload) else { return review.refuse(.notGitObject) }
        review.kind = obj.isTag ? .tag : .commit
        // Text that displays differently from its bytes (bidi overrides, zero-width marks) could
        // hide what is signed, so it is refused. A stray variation selector
        // changes nothing around it, so it gets a mark and a notice instead.
        guard let text = String(data: payload, encoding: .utf8),
              !text.unicodeScalars.contains(where: { Self.hidden($0) && !ShownText.isSelector($0) }) else {
            return review.refuse(.hiddenCharacters)
        }
        // Nothing is cut here: the card folds a long text, and each fold can be opened.
        let author = (obj.headers["author"] ?? obj.headers["tagger"])?.first.map(GitObject.who)
        let committer = obj.headers["committer"]?.first.map(GitObject.who)
        let remote = r.remote.flatMap(GitRemote.display)
        review.facts = .git(GitFacts(
            tag: obj.isTag ? .init(name: ShownText.oneLine(obj.headers["tag"]?.first ?? ""),
                                   object: obj.headers["object"]?.first ?? "",
                                   objectType: obj.headers["type"]?.first ?? "") : nil,
            subject: ShownText.oneLine(obj.subject),
            // git takes a line of non-ASCII spaces as the subject. It would look like no message.
            subjectIsBlank: !obj.subject.isEmpty && obj.subject.allSatisfy(\.isWhitespace),
            body: obj.bodyLines.map(ShownText.messageLine),
            author: author.map(ShownText.oneLine),
            // Normal after a rebase or a cherry-pick of someone else's commit.
            otherCommitter: committer == author ? nil : committer.map(ShownText.oneLine),
            tree: obj.headers["tree"]?.first,
            parentIDs: obj.headers["parent"] ?? [],
            // Its SHA-512 is the one in the data to sign.
            files: FileList.of(payload, hash: sig.hash, objects: r.objects),
            committer: committer.map(ShownText.oneLine),
            signedHash: sig.hash.hex,
            unusualFields: Self.unusualFields(obj),
            strayMarks: ShownText.straySelectors(text) + ShownText.withoutPiles(text).cut,
            isRelease: obj.isRelease,
            showsRemote: remote != nil,
            remoteHidden: remote == nil && r.remote?.contains { !$0.isWhitespace } == true,
            contentID: Self.contentID(obj)))
        review.status = .approvable
    }

    /// The fields that git does not always write. The agent can invent a name, also one that reads like a
    /// sentence of ours, so all odd names are one field with no name.
    private static func unusualFields(_ obj: GitObject) -> [GitFacts.Field] {
        let isPlain = { (s: String) in s.utf8.count <= 64 && s.utf8.allSatisfy { ($0 | 0x20) >= 0x61 && ($0 | 0x20) <= 0x7A || (0x30...0x39).contains($0) || $0 == 0x2D } }
        let fields = obj.headers.filter { !GitObject.fixedHeaders.contains($0.key) }
        let odd = fields.filter { !isPlain($0.key) }.reduce(0) { $0 + $1.value.count }
        return (odd > 0 ? [.init(name: "", count: odd)] : [])
            + fields.filter { isPlain($0.key) }.sorted { $0.key < $1.key }.map { .init(name: $0.key, count: $0.value.count) }
    }

    /// The dates change on each try, so they do not count.
    private static func contentID(_ obj: GitObject) -> String {
        var h = SHA256()
        let fields = obj.headers.sorted { $0.key < $1.key }.flatMap { name, values in
            [name] + values.map { ["author", "committer", "tagger"].contains(name) ? GitObject.who($0) : $0 }
        }
        for line in fields + [""] + [obj.subject] + obj.bodyLines { h.update(data: Data((line + "\n").utf8)) }
        return Data(h.finalize()).hex
    }

    /// Characters that do not show or that change how other text shows, except tab and newline:
    /// control and format characters, Unicode line and paragraph separators, and characters that
    /// draw as nothing (Hangul fillers, variation selectors, the blank Braille pattern).
    /// `ShownText.hasHidden` allows a variation selector after an emoji. The git check marks a
    /// stray U+FE0E or U+FE0F and does not refuse it.
    static func hidden(_ u: Unicode.Scalar) -> Bool {
        if u.isASCII { return u != "\n" && u != "\t" && (u.value < 0x20 || u.value == 0x7F) }
        switch u.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator: return true
        default: return u.properties.isDefaultIgnorableCodePoint || u == "\u{2800}"
        }
    }
}

/// An `sshsig` signed-data blob: "SSHSIG", namespace, reserved, hash algorithm, hash.
/// Shared, so a later file-signing method can reuse it.
public struct SSHSig {
    public var namespace: String
    public var hashAlgorithm: String
    public var hash: Data

    public init?(_ data: Data) {
        guard data.count > 6, data.prefix(6) == Data("SSHSIG".utf8) else { return nil }
        var rd = SSHReader(data.dropFirst(6))
        guard let ns = try? rd.text(), (try? rd.string()) != nil, let alg = try? rd.text(),
              let h = try? rd.string(), rd.atEnd else { return nil }
        namespace = ns
        hashAlgorithm = alg
        hash = h
    }
}
