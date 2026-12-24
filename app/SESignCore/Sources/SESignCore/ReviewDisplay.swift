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

    /// One line of at most `max` characters: hidden characters, newlines, and tabs become U+FFFD.
    /// Text that is too long loses its end, or its start with `keepEnd` (a path ends with the
    /// folder that names the repo).
    static func clean(_ text: String, max: Int = 200, keepEnd: Bool = false) -> String {
        let s = text.unicodeScalars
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

    /// The first `max` characters, and how many are left out. Hidden characters become U+FFFD.
    static func clip(_ text: String, max: Int) -> String {
        let s = text.unicodeScalars
        let to = s.index(s.startIndex, offsetBy: max, limitedBy: s.endIndex) ?? s.endIndex
        var shown = String.UnicodeScalarView()
        for i in s[..<to].indices { shown.append(hides(s, i) ? "\u{FFFD}" : s[i]) }
        guard to < s.endIndex else { return String(shown) }
        return String(shown) + "… (+\(s.distance(from: to, to: s.endIndex)) characters)"
    }
}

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
        var lines: [Substring] = []
        var rest = value[...]
        while !rest.isEmpty {
            lines.append(rest.prefix(32))
            rest = rest.dropFirst(32)
        }
        return lines.joined(separator: "\n")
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

    /// The count in the git check's last body line "... N more lines", or nil when the body has
    /// no such line. The check adds it only after `GitSignatureCheck.bodyLines` real lines.
    var bodyMarkerCount: Int? {
        guard body.count > GitSignatureCheck.bodyLines, let last = body.last,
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
