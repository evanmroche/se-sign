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

    public func check(_ review: inout Review, request r: SignRequest, data: Data, context c: CheckContext) {
        // 1. The data must be an sshsig signed-data blob.
        guard let sig = SSHSig(data) else { return review.refuse("Not a signature request") }
        // 2. Only git signatures, hashed with SHA-512.
        guard sig.namespace == "git" else { return review.refuse("Namespace is \(ShownText.clean(sig.namespace, max: 64)), not git") }
        guard sig.hashAlgorithm == "sha512" else { return review.refuse("Hash is \(ShownText.clean(sig.hashAlgorithm, max: 64)), not sha512") }
        // 3. The payload must hash to exactly what the phone is asked to sign.
        guard let p = r.payload, let payload = Data(base64Encoded: p) else { return review.refuse("No payload to check") }
        guard Data(SHA512.hash(data: payload)) == sig.hash else { return review.refuse("Payload does not match") }
        // 4. Show the commit (or tag) that the hash covers.
        guard let obj = GitObject(payload) else { return review.refuse("Payload is not a git object") }
        // Text that displays differently from its bytes (bidi overrides, zero-width marks) could
        // hide what is signed, so it is refused (security review L1). A stray variation selector
        // changes nothing around it, so it gets a mark and a warning row instead.
        guard let text = String(data: payload, encoding: .utf8),
              !text.unicodeScalars.contains(where: { Self.hidden($0) && !ShownText.isSelector($0) }) else {
            return review.refuse("Commit text has hidden control characters")
        }
        review.title = obj.subject.isEmpty ? "(no message)" : ShownText.clip(obj.subject, max: Self.maxLine)
        review.body = obj.bodyLines.prefix(Self.bodyLines).map { ShownText.clip($0, max: Self.maxLine) }
        if obj.bodyLines.count > Self.bodyLines { review.body.append("... \(obj.bodyLines.count - Self.bodyLines) more lines") }
        // git takes a line of non-ASCII spaces as the subject. An empty title would hide that.
        if !obj.subject.isEmpty, obj.subject.allSatisfy(\.isWhitespace) {
            review.title = "(blank first line)"
            review.rows.append(.init("exclamationmark.triangle.fill", "Subject", "The first line has only special spaces", .warning))
        }
        let strays = ShownText.straySelectors(text)
        if strays > 0 {
            review.rows.append(.init("exclamationmark.triangle.fill", "Hidden characters",
                                     "Emoji style marks (U+FE0E or U+FE0F) with no emoji: \(strays)", .warning))
        }
        // The card shows only what the owner can judge: who, where, and anything unusual. Tree and
        // parent hashes are left out. Unusual headers (encoding, mergetag, extra headers) still
        // get a warning row.
        for (k, values) in obj.headers.sorted(by: { $0.key < $1.key }) where !GitObject.fixedHeaders.contains(k) {
            review.rows.append(.init("exclamationmark.triangle.fill", "Header", "\(ShownText.clean(k, max: 64)) (\(values.count))", .warning))
        }
        // The cards cut a long title, so they say that there is more of it.
        let length = obj.subject.unicodeScalars.count
        if length > Self.longSubject {
            review.rows.append(.init("exclamationmark.triangle.fill", "Subject", "Long: \(length) characters. The card may cut it.", .warning))
        }
        if obj.isTag {
            review.kindLabel = "GIT TAG SIGNATURE"
            review.verb = "Sign tag"
            if let t = obj.headers["tag"]?.first { review.rows.append(.init("tag.fill", "Tag", ShownText.clip(t, max: Self.maxValue))) }
            // Which commit the tag points at: without it, a tag on the wrong commit looks the same.
            // The whole ID: another commit can be made to share the first few characters.
            if let o = obj.headers["object"]?.first { review.rows.append(.init("number", "Object", o, .mono)) }
            if let type = obj.headers["type"]?.first, type != "commit" {
                review.rows.append(.init("exclamationmark.triangle.fill", "Tag type", "Tags a \(type), not a commit", .warning))
            }
        }
        if let a = obj.headers["author"]?.first ?? obj.headers["tagger"]?.first {
            let who = GitObject.who(a)
            review.rows.append(.init("person.fill", obj.isTag ? "Tagger" : "Author", ShownText.clip(who, max: Self.maxValue)))
            // Normal after a rebase or a cherry-pick of someone else's commit.
            if let c = obj.headers["committer"]?.first.map(GitObject.who), c != who {
                review.rows.append(.init("person.fill.questionmark", "Committer", ShownText.clip(c, max: Self.maxValue), .warning))
            }
        }
        if (obj.headers["parent"] ?? []).count > 1 {
            review.rows.append(.init("arrow.triangle.merge", "Merge", "\(obj.headers["parent"]!.count) parents"))
        }
        // The repo: its remote, as the git wrapper read it, else the caller's folder. With a
        // remote, the folder is still there with "Show details".
        let cwd = ShownText.clean(r.caller?.cwd ?? "", keepEnd: true)
        if let remote = r.remote.flatMap(GitRemote.display) {
            review.rows.append(.init("arrow.triangle.branch", "Repo", remote, .vmSays))
            if !cwd.isEmpty { review.rows.append(.init("folder.fill", "Folder", cwd, .vmSays)) }
        } else if !cwd.isEmpty {
            review.rows.append(.init("folder.fill", "Repo", cwd, .vmSays))
        }
        if let raw = r.remote, GitRemote.display(raw) == nil, !raw.allSatisfy(\.isWhitespace) {
            review.rows.append(.init("exclamationmark.triangle.fill", "Remote", "Not shown: too long, or it has hidden characters", .warning))
        }
        review.status = .approvable
    }
}

extension GitSignatureCheck {
    /// The most message lines the card shows after the subject.
    static let bodyLines = 6
    /// The most characters of the subject, and of one message line.
    static let maxLine = 500
    /// The most characters of a name in a row.
    static let maxValue = 200
    /// A subject longer than this gets a warning row.
    static let longSubject = 200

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
