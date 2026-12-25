import Foundation

/// Text that someone else chose, made safe to show. Nothing goes away without a sign: a hidden
/// character becomes U+FFFD, and cut text gets "…".
enum ShownText {
    /// True when `text` has a character that does not show, or that changes how the text around it
    /// shows (`GitSignatureCheck.hidden`). A variation selector is fine where it belongs: after an
    /// emoji, or in a keycap such as "1" + U+FE0F + U+20E3.
    static func hasHidden(_ text: String) -> Bool {
        let s = text.unicodeScalars
        return s.indices.contains { hides(s, $0) }
    }

    /// How many variation selectors U+FE0E and U+FE0F are where they do nothing, such as after a
    /// letter. They are common in generated text, and `clip` shows each one as U+FFFD.
    static func straySelectors(_ text: String) -> Int {
        let s = text.unicodeScalars
        return s.indices.reduce(0) { $0 + (isSelector(s[$1]) && hides(s, $1) ? 1 : 0) }
    }

    /// True for the two variation selectors that choose between the text and the emoji form.
    static func isSelector(_ u: Unicode.Scalar) -> Bool { u == "\u{FE0E}" || u == "\u{FE0F}" }

    private static func hides(_ s: String.UnicodeScalarView, _ i: String.Index) -> Bool {
        guard GitSignatureCheck.hidden(s[i]) else { return false }
        guard isSelector(s[i]), i > s.startIndex else { return true }
        let before = s[s.index(before: i)]
        guard before.properties.isEmoji else { return true }
        if !before.isASCII { return false }
        let next = s.index(after: i)
        return next == s.endIndex || s[next] != "\u{20E3}"
    }

    /// The most accents on one letter, and on one side of it. More of them print over the lines above and below.
    /// Vietnamese needs 2 above a letter, and Hebrew needs 3 on different sides.
    static let maxAccents = 4, maxOnOneSide = 2

    /// The text with each longer pile of accents cut, and U+FFFD in place of the rest. `cut`: how many are gone.
    static func withoutPiles(_ text: String) -> (text: String, cut: Int) {
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return (text, 0) }
        var out = String.UnicodeScalarView(), pile: [Unicode.CanonicalCombiningClass] = [], isFull = false, cut = 0
        for u in text.unicodeScalars {
            switch u.properties.generalCategory {
            // `hides` looks at the variation selectors.
            case .nonspacingMark where !isSelector(u), .enclosingMark where !isSelector(u):
                let side = u.properties.canonicalCombiningClass
                // Marks of the class 0 do not stack by rule, so only the first limit counts for them.
                if !isFull, pile.count < maxAccents, side == .notReordered || pile.filter({ $0 == side }).count < maxOnOneSide {
                    pile.append(side)
                    out.append(u)
                    continue
                }
                cut += 1
                if !isFull { out.append("\u{FFFD}") }
                isFull = true
            default:
                pile = []
                isFull = false
                out.append(u)
            }
        }
        return cut == 0 ? (text, 0) : (String(out), cut)
    }

    /// One line of at most `max` characters: hidden characters, newlines, and tabs become U+FFFD.
    /// Text that is too long loses its end, or its start with `keepEnd` (a path ends with the
    /// folder that names the repo).
    static func clean(_ text: String, max: Int = 200, keepEnd: Bool = false) -> String {
        let s = withoutPiles(text).text.unicodeScalars
        let from = keepEnd ? s.index(s.endIndex, offsetBy: -max, limitedBy: s.startIndex) ?? s.startIndex : s.startIndex
        let to = keepEnd ? s.endIndex : s.index(s.startIndex, offsetBy: max, limitedBy: s.endIndex) ?? s.endIndex
        var out = String.UnicodeScalarView()
        if from > s.startIndex { out.append("…") }
        for i in s[from..<to].indices {
            out.append(s[i] == "\n" || s[i] == "\t" || hides(s, i) ? "\u{FFFD}" : s[i])
        }
        if to < s.endIndex { out.append("…") }
        return String(out)
    }

    /// The whole text on one line. A run of spaces, tabs and line breaks shows as one space, so
    /// the text cannot line up in columns. A hidden character shows as U+FFFD.
    static func oneLine(_ text: String) -> String { drawn(text, keepIndent: false) }

    /// One line of a message, whole. As `oneLine`, but up to 4 spaces at its start stay.
    static func messageLine(_ text: String) -> String { drawn(text, keepIndent: true) }

    /// True for plain ASCII with single spaces, which is most text. The Unicode tables are slow on
    /// 1 MiB of it.
    private static func isDrawnAsIs(_ text: String) -> Bool {
        var last: UInt8 = 0
        for b in text.utf8 {
            guard b >= 0x20, b < 0x7F, b != 0x20 || last != 0x20 else { return false }
            last = b
        }
        return true
    }

    private static func drawn(_ text: String, keepIndent: Bool) -> String {
        if isDrawnAsIs(text) { return text }
        let s = withoutPiles(text).text.unicodeScalars
        var out = String.UnicodeScalarView()
        var spaces = 0, start = true
        func flush() {
            guard spaces > 0 else { return }
            out.append(contentsOf: repeatElement(" ", count: keepIndent && start ? min(spaces, 4) : 1))
            spaces = 0
        }
        for i in s.indices {
            let u = s[i]
            if u == " " || u == "\n" || u == "\t" || (u.properties.isWhitespace && !GitSignatureCheck.hidden(u)) {
                spaces += u == "\t" ? 4 : 1
                continue
            }
            flush()
            start = false
            out.append(hides(s, i) ? "\u{FFFD}" : u)
        }
        flush()
        return String(out)
    }

    /// The text in lines of `n` characters.
    static func lines(_ text: String, of n: Int) -> String {
        var lines: [Substring] = []
        var rest = text[...]
        while !rest.isEmpty {
            lines.append(rest.prefix(n))
            rest = rest.dropFirst(n)
        }
        return lines.joined(separator: "\n")
    }

    /// The first `max` characters, and how many are left out. Hidden characters become U+FFFD.
    static func clip(_ text: String, max: Int) -> String {
        let s = withoutPiles(text).text.unicodeScalars
        let to = s.index(s.startIndex, offsetBy: max, limitedBy: s.endIndex) ?? s.endIndex
        var shown = String.UnicodeScalarView()
        for i in s[..<to].indices { shown.append(hides(s, i) ? "\u{FFFD}" : s[i]) }
        guard to < s.endIndex else { return String(shown) }
        return String(shown) + "… (+\(s.distance(from: to, to: s.endIndex)) characters)"
    }
}

/// A long text with a visible cut. One rule for every surface: the shown part ends in "…", the
/// number of characters left out is known, and the whole text is here to open.
public struct CutText: Equatable, Codable, Sendable {
    /// The most characters of a subject or a tag name.
    public static let subjectMax = 120
    /// The most characters of any other value.
    public static let valueMax = 200

    public let whole: String
    public let shown: String
    /// The characters that `shown` leaves out. 0: nothing is cut.
    public let more: Int

    public var isCut: Bool { more > 0 }

    public init(_ text: String, max: Int = CutText.valueMax) {
        whole = text
        let s = text.unicodeScalars
        if let to = s.index(s.startIndex, offsetBy: max, limitedBy: s.endIndex), to < s.endIndex {
            shown = String(s[..<to]) + "…"
            more = s.distance(from: to, to: s.endIndex)
        } else {
            shown = text
            more = 0
        }
    }
}

// MARK: The cards of today

/// What a card shows of a review, with "Show details" on or off. Pure, so the tests run on
/// every platform. Theme.swift and the cards only draw it.
extension Review.Row {
    /// True for values drawn in a monospaced font: fingerprints and hashes.
    public var isMono: Bool { style == .mono || label == "Host key" }

    /// The value as drawn. A long monospaced value with no spaces (a fingerprint) breaks into
    /// lines of 32 characters. Left to wrap on its own, the text system adds a hyphen that is
    /// not in the fingerprint.
    public var displayValue: String {
        guard isMono, value.count > 32, !value.contains(" ") else { return value }
        return ShownText.lines(value, of: 32)
    }
}

extension Review {
    /// The labels of rows that say WHAT is signed or WHO asks. The compact view never hides them.
    /// Each label is one a check really adds:
    /// - GitSignatureCheck: Tag, Object (without it, a tag on the wrong commit looks the same),
    ///   Author, Tagger, Merge, Repo.
    /// - SSHLoginCheck: User, Host, Host key. The desk (Desk.swift) adds "ssh knows" for an unknown host.
    /// - SSHCertCheck: Allows.
    /// - Checks.callerRows: Caller.
    public static let essentialLabels: Set<String> = [
        "Tag", "Object", "Author", "Tagger", "Merge", "Repo",
        "User", "Host", "Host key", "ssh knows", "Allows", "Caller",
    ]

    /// The labels of rows that only "Show details" shows. Each label is one a check really adds:
    /// - GitSignatureCheck: Folder, the caller's folder when the Repo row shows the remote.
    /// - SSHLoginCheck: Host certificate.
    /// - SSHCertCheck: Certified key, Principal.
    public static let detailLabels: Set<String> = ["Folder", "Host certificate", "Certified key", "Principal"]

    /// The rows to show. The rule keeps rows by meaning, not by position. With details off, it
    /// keeps, in their order:
    /// 1. every warning and danger row;
    /// 2. every "VM says" row, except those in `detailLabels`;
    /// 3. every row whose label is in `essentialLabels`;
    /// 4. the first two other rows.
    /// So a row that warns, names what is signed, or names who asks is never hidden.
    public func visibleRows(showDetails: Bool) -> [Row] {
        if showDetails { return rows }
        var plain = 0
        return rows.filter { r in
            if r.style == .warning || r.style == .danger { return true }
            if Self.detailLabels.contains(r.label) { return false }
            if r.style == .vmSays { return true }
            if Self.essentialLabels.contains(r.label) { return true }
            plain += 1
            return plain <= 2
        }
    }

    /// The most message lines, and characters of one line, in `body`.
    static let oldBodyLines = 6
    static let oldMaxLine = 500

    /// The count in the last body line "... N more lines", or nil when the body has no such line.
    /// `fillOldCard` adds it only after `oldBodyLines` real lines.
    var bodyMarkerCount: Int? {
        guard body.count > Self.oldBodyLines, let last = body.last,
              last.hasPrefix("... "), last.hasSuffix(" more lines") else { return nil }
        return Int(last.dropFirst(4).dropLast(11))
    }

    /// The message lines to show. With details on: the body unchanged. With details off: the
    /// first two real lines, and "+K more lines" for the K real lines left out. The check's own
    /// "... N more lines" line is not a real line: its N adds to K.
    public func visibleBody(showDetails: Bool) -> [String] {
        if showDetails { return body }
        let marker = bodyMarkerCount
        let real = marker == nil ? body : Array(body.dropLast())
        let hidden = max(real.count - 2, 0) + (marker ?? 0)
        if hidden == 0 { return real }
        return Array(real.prefix(2)) + ["+\(hidden) more \(hidden == 1 ? "line" : "lines")"]
    }

    /// True when the compact view hides at least one row or message line.
    public var hasDetails: Bool {
        visibleRows(showDetails: false).count < rows.count || visibleBody(showDetails: false) != body
    }
}

extension Review {
    /// Fills in the title, rows and body that the cards, lists and banners of today draw. They have
    /// no way to open a long text, so it is cut here. `CardModel` has the whole text.
    mutating func fillOldCard(_ r: SignRequest) {
        switch facts {
        case .login(let f)?: oldLogin(f)
        case .git(let f)?: oldGit(f)
        case .access(let f)?: oldAccess(f)
        case nil: break
        }
        // The relay's name is in the card's header, so it gets no row.
        rows += Self.oldCaller(r)
    }

    private mutating func warn(_ label: String, _ value: String, icon: String = "exclamationmark.triangle.fill") {
        rows.append(.init(icon, label, value, .warning))
    }

    private mutating func oldLogin(_ f: LoginFacts) {
        var name = "unknown host"
        if case .trusted(let n) = f.host { name = n }
        title = "\(f.account)\(f.extra == nil ? "" : ":…")@\(name)"
        // A trusted host gets one short row; the fingerprint shows only for an unknown host, where
        // the owner must judge it.
        if case .trusted = f.host {
            rows.append(.init("lock.shield.fill", "Host", "\(name), trusted key"))
        } else {
            rows.append(.init("exclamationmark.shield.fill", "Host", "Unknown host key", .danger))
            rows.append(.init("key.horizontal", "Host key", f.fingerprint, .danger))
            if case .differentKey(let n, _) = f.host {
                rows.append(.init("exclamationmark.shield.fill", "Host name", "\(n) is already trusted with another key", .danger))
            }
        }
        if f.isCertificate {
            rows.append(.init("doc.text", "Host certificate", "The server sent one. Agent Sign checked the key in it, not who signed it."))
        }
        // The title can be cut, and ":" can put any text in it, so the account has its own row.
        rows.append(.init("person.fill", "User", f.account))
        if let extra = f.extra {
            warn("After the user", "\(extra) (most servers ignore this and log in as \(f.account))")
        }
        // Without the host key in the signed login, only the client's session-bind names the host.
        if !f.namesHostKey {
            warn("Host check", "The signed login does not name the host key. Normal for servers that do not support it: OpenSSH before 8.9, and some git hosts such as GitLab.com and Bitbucket.")
        }
        if f.service != "ssh-connection" { warn("Service", ShownText.clean(f.service, max: 64)) }
        if f.forwarded { rows.append(.init("arrow.triangle.branch", "Path", "Through a forwarded agent", .danger)) }
    }

    private mutating func oldGit(_ f: GitFacts) {
        func cut(_ s: String) -> String { ShownText.clip(s, max: CutText.valueMax) }
        title = f.subject.isEmpty ? "(no message)" : ShownText.clip(f.subject, max: Self.oldMaxLine)
        body = f.body.prefix(Self.oldBodyLines).map { ShownText.clip($0, max: Self.oldMaxLine) }
        if f.body.count > Self.oldBodyLines { body.append("... \(f.body.count - Self.oldBodyLines) more lines") }
        if f.subjectIsBlank {
            title = "(blank first line)"
            warn("Subject", "The first line has only special spaces")
        }
        if f.strayMarks > 0 {
            warn("Hidden characters", "Emoji style marks (U+FE0E or U+FE0F) with no emoji: \(f.strayMarks)")
        }
        for h in f.unusualFields { warn("Header", "\(h.name.isEmpty ? "Odd name" : h.name) (\(h.count))") }
        let length = f.subject.unicodeScalars.count
        if length > CutText.subjectMax { warn("Subject", "Long: \(length) characters. The card may cut it.") }
        if let t = f.tag {
            kindLabel = "GIT TAG SIGNATURE"
            verb = "Sign tag"
            rows.append(.init("tag.fill", "Tag", cut(t.name)))
            rows.append(.init("number", "Object", t.object, .mono))
            if t.objectType != "commit" { warn("Tag type", "Does not tag a commit") }
        }
        if let who = f.author { rows.append(.init("person.fill", f.tag == nil ? "Author" : "Tagger", cut(who))) }
        if let c = f.otherCommitter { warn("Committer", cut(c), icon: "person.fill.questionmark") }
        if f.parents > 1 { rows.append(.init("arrow.triangle.merge", "Merge", "\(f.parents) parents")) }
        // A path ends with the folder that names the repo, so it loses its start.
        let path = { (c: Claim) in ShownText.clean(c.text, max: CutText.valueMax, keepEnd: true) }
        if let repo = claims.repo {
            rows.append(f.showsRemote ? .init("arrow.triangle.branch", "Repo", repo.text, .vmSays)
                : .init("folder.fill", "Repo", path(repo), .vmSays))
        }
        if let folder = claims.folder { rows.append(.init("folder.fill", "Folder", path(folder), .vmSays)) }
        if f.remoteHidden { warn("Remote", "Not shown: too long, or it has hidden characters") }
    }

    private mutating func oldAccess(_ f: AccessFacts) {
        title = "SSH access for \(relayName)"
        // Only what the certificate itself allows. How long a session stays open is up to the server.
        rows.append(.init("lock.open.fill", "Allows", "New SSH logins until the time ends"))
        rows.append(.init("key.horizontal", "Certified key", f.fingerprint, .mono))
        rows.append(.init("person.fill", "Principal", f.principal))
    }

    /// "git < bash < claude, as dev": at most 3 programs of the chain, and the user. No pid.
    private static func oldCaller(_ r: SignRequest) -> [Row] {
        guard let c = r.caller else { return [] }
        var parts: [String] = []
        if let chain = c.chain, !chain.isEmpty {
            parts.append(chain.prefix(3).map { ShownText.clean($0, max: 64) }.joined(separator: " < ") + (chain.count > 3 ? " < ..." : ""))
        }
        if let u = c.user { parts.append("as \(ShownText.clean(u, max: 64))") }
        guard !parts.isEmpty else { return [] }
        return [.init("terminal", "Caller", parts.joined(separator: ", "), .vmSays)]
    }
}
