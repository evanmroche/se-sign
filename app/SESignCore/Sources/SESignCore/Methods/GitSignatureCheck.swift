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
        guard sig.namespace == "git" else { return review.refuse("Namespace is \(sig.namespace), not git") }
        guard sig.hashAlgorithm == "sha512" else { return review.refuse("Hash is \(sig.hashAlgorithm), not sha512") }
        // 3. The payload must hash to exactly what the phone is asked to sign.
        guard let p = r.payload, let payload = Data(base64Encoded: p) else { return review.refuse("No payload to check") }
        guard Data(SHA512.hash(data: payload)) == sig.hash else { return review.refuse("Payload does not match") }
        // 4. Show the commit (or tag) that the hash covers.
        guard let obj = GitObject(payload) else { return review.refuse("Payload is not a git object") }
        // Text that displays differently from its bytes (bidi overrides, zero-width marks) could
        // hide what is signed, so it is refused (security review L1).
        if let text = String(data: payload, encoding: .utf8), text.unicodeScalars.contains(where: Self.hidden) {
            return review.refuse("Commit text has hidden control characters")
        }
        review.title = obj.subject.isEmpty ? "(no message)" : obj.subject
        review.body = Array(obj.bodyLines.prefix(40))
        if obj.bodyLines.count > 40 { review.body.append("... \(obj.bodyLines.count - 40) more lines") }
        // Every header is shown. Unusual ones (encoding, mergetag, extra headers) get a warning.
        let known: Set<String> = ["tree", "parent", "author", "committer", "object", "type", "tag", "tagger"]
        for (k, values) in obj.headers.sorted(by: { $0.key < $1.key }) where !known.contains(k) {
            review.rows.append(.init("exclamationmark.triangle.fill", "Header", "\(k) (\(values.count))", .warning))
        }
        if obj.isTag {
            review.kindLabel = "GIT TAG SIGNATURE"
            review.verb = "Sign tag"
            if let t = obj.headers["tag"]?.first { review.rows.append(.init("tag.fill", "Tag", t)) }
            if let o = obj.headers["object"]?.first { review.rows.append(.init("number", "Object", String(o.prefix(10)), .mono)) }
        }
        if let a = obj.headers["author"]?.first ?? obj.headers["tagger"]?.first {
            review.rows.append(.init("person.fill", obj.isTag ? "Tagger" : "Author", GitObject.person(a)))
        }
        if let t = obj.headers["tree"]?.first { review.rows.append(.init("tree", "Tree", String(t.prefix(10)), .mono)) }
        let parents = obj.headers["parent"] ?? []
        if !obj.isTag {
            review.rows.append(.init("arrow.triangle.merge", parents.count > 1 ? "Parents" : "Parent",
                                     parents.isEmpty ? "none (first commit)" : parents.map { String($0.prefix(10)) }.joined(separator: " "),
                                     .mono))
        }
        if let cwd = r.caller?.cwd, !cwd.isEmpty { review.rows.append(.init("folder.fill", "Repo", cwd, .vmSays)) }
        review.status = .approvable
    }
}

extension GitSignatureCheck {
    /// Control and format characters, except tab and newline.
    static func hidden(_ u: Unicode.Scalar) -> Bool {
        if u == "\n" || u == "\t" { return false }
        switch u.properties.generalCategory {
        case .control, .format: return true
        default: return false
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
