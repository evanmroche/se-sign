import Foundation

/// Names that a person reads to decide: host names and account names. Pure, so the tests run on
/// every platform.
public enum HostName {
    public static let maxLength = 253

    /// Letters, digits, dot, dash and underscore of ASCII only: a letter of another alphabet can
    /// look the same as one of a trusted name.
    public static func isValid(_ name: String) -> Bool {
        (1...maxLength).contains(name.utf8.count) && name.unicodeScalars.allSatisfy(isPlain)
    }

    private static func isPlain(_ u: Unicode.Scalar) -> Bool {
        isDigit(u) || ("a"..."z").contains(u) || ("A"..."Z").contains(u) || u == "." || u == "-" || u == "_"
    }

    private static func isDigit(_ u: Unicode.Scalar) -> Bool { ("0"..."9").contains(u) }

    /// A short name from a relay or a request, when it can stand in a sentence of ours. Nil: use neutral
    /// words. Any other text can hold a sentence of its own.
    static func inSentence(_ name: String) -> String? { name.utf8.count <= RelayClaims.maxName && isValid(name) ? name : nil }

    /// An account name that can stand in a sentence. Any other name is the client's own text and
    /// can copy a host or our words.
    public static func isPlainUser(_ name: String) -> Bool {
        let body = name.hasSuffix("$") ? name.unicodeScalars.dropLast() : name.unicodeScalars[...]
        return !body.isEmpty && name.unicodeScalars.count <= 32 && body.allSatisfy(isPlain)
    }

    /// The same name for DNS: the case and a dot at the end do not count.
    public static func same(_ a: String, _ b: String) -> Bool { plain(a) == plain(b) }

    /// True when two different names are easy to mix up: they draw alike, or one letter differs.
    /// Names that differ only in one digit, such as db-01 and db-02, are normal.
    public static func looksLike(_ a: String, _ b: String) -> Bool {
        let a = plain(a), b = plain(b)
        guard a != b, !a.isEmpty, !b.isEmpty else { return false }
        if a.count == b.count {
            let changed = zip(a, b).filter { $0 != $1 }
            if changed.count == 1, isDigit(changed[0].0), isDigit(changed[0].1) { return false }
        }
        let fa = folded(a), fb = folded(b)
        if fa == fb { return true }
        return min(a.count, b.count) >= 4 && oneStep(fa, fb)
    }

    private static func plain(_ s: String) -> [Unicode.Scalar] {
        var u = Array(s.lowercased().unicodeScalars)
        if u.last == "." { u.removeLast() }
        return u
    }

    /// Letters that draw alike become one letter.
    private static func folded(_ s: [Unicode.Scalar]) -> [Unicode.Scalar] {
        var out: [Unicode.Scalar] = []
        for u in s {
            switch u {
            case "0": out.append("o")
            case "1", "i": out.append("l")
            case "n" where out.last == "r": out[out.count - 1] = "m"
            case "v" where out.last == "v": out[out.count - 1] = "w"
            default: out.append(u)
            }
        }
        return out
    }

    /// True when one letter added, missing, changed, or swapped with the next makes `a` into `b`.
    private static func oneStep(_ a: [Unicode.Scalar], _ b: [Unicode.Scalar]) -> Bool {
        let (a, b) = a.count <= b.count ? (a, b) : (b, a)
        guard b.count - a.count <= 1, let i = b.indices.first(where: { $0 >= a.count || a[$0] != b[$0] }) else { return false }
        if a.count < b.count { return a[i...] == b[(i + 1)...] }
        if a[(i + 1)...] == b[(i + 1)...] { return true }
        return i + 1 < a.count && a[i] == b[i + 1] && a[i + 1] == b[i] && a[(i + 2)...] == b[(i + 2)...]
    }

    /// What the trust sheet says about a name that the owner typed.
    public enum Choice: Equatable {
        case empty
        case bad
        /// The owner trusts another key under this name. The name as it is stored.
        case second(String)
        /// It looks like this other trusted name.
        case near(String)
        case ok

        public var mayTrust: Bool { self != .empty && self != .bad }
    }

    /// `pins`: host key fingerprint to name, without the key that is trusted now.
    public static func choice(_ typed: String, pins: [String: String]) -> Choice {
        let name = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return .empty }
        guard isValid(name) else { return .bad }
        let names = Set(pins.values).sorted()
        if let s = names.first(where: { same($0, name) }) { return .second(s) }
        if let n = names.first(where: { looksLike($0, name) }) { return .near(n) }
        return .ok
    }
}
