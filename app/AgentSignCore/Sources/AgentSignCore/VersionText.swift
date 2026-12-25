import Foundation

/// How versions show. They come from the relays, so they are cleaned, for display only, and never part
/// of a command.
public enum VersionText {
    public static let maxLength = 24

    /// "1.4.0" of "1.4.0+<commit>".
    public static func clean(_ v: String) -> String {
        let release = v.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? v
        let text = ShownText.clean(ShownText.oneLine(release), max: maxLength)
        return text.isEmpty ? "?" : text
    }

    /// The version as a relay wrote it, with its commit, for the clipboard. "1.4.0+" and 40 letters fit.
    static func whole(_ v: String) -> String { ShownText.clean(ShownText.oneLine(v), max: 80) }

    public static func claim(_ v: String) -> Claim? { Claim(clean(v)) }

    /// The numbers of "1.4.0". Nil: no release version, such as a build of the owner.
    static func numbers(_ v: String) -> [Int]? {
        let parts = clean(v).split(separator: ".", omittingEmptySubsequences: false).map { p in
            p.utf8.allSatisfy { (0x30...0x39).contains($0) } ? Int(p) : nil
        }
        guard parts.count == 3, parts.allSatisfy({ $0 != nil }) else { return nil }
        let n = parts.compactMap { $0 }
        return n == [0, 0, 0] ? nil : n
    }

    /// False also when one of them has no order.
    public static func isOlder(_ a: String, than b: String) -> Bool {
        guard let a = numbers(a), let b = numbers(b) else { return false }
        return a.lexicographicallyPrecedes(b)
    }

    /// The highest release that a relay runs.
    public static func newest(_ all: [RelayStatus]) -> String? {
        all.map(\.version).filter { numbers($0) != nil }.max { isOlder($0, than: $1) }
    }

    /// The state of a relay that answers, in the words of the iPhone. `others`: every relay, to name the
    /// version of a commit.
    static func relay(_ s: RelayStatus, newest: String?, others: [RelayStatus]) -> (Tone, String) {
        let target = s.update.target.flatMap { t in others.first { !t.isEmpty && $0.commit == t } }.map { clean($0.version) }
        let isBehind = newest.map { isOlder(s.version, than: $0) } ?? false
        switch s.update.state {
        case "checking" where isBehind || target != nil: return (.busy, "Updating\(to(target ?? newest.map(clean))): checking")
        case "building": return (.busy, "Updating\(to(target ?? newest.map(clean))): building")
        case "installing": return (.busy, "Updating\(to(target ?? newest.map(clean))): installing")
        case "waiting": return (.busy, "Updating\(to(target ?? newest.map(clean))): waits for a request to end")
        case "failed":
            let v = clean(s.version), new = target ?? "The new version"
            // The words of the relay's updater. They only choose our words.
            return s.update.error?.contains("did not stay up") == true ? (.notice, "\(new) did not start, so \(v) is back.")
                : (.notice, "\(new) could not be installed. It stays on \(v).")
        default: break
        }
        // With an error, the relay could not read the state, which does not mean that updates are off.
        if s.update.mode == "off", s.update.error == nil { return (.notice, "Updates are off. Agent Sign Desk shows how to turn them on.") }
        if isBehind, let newest { return (.gray, "Behind. The newest release is \(clean(newest)).") }
        return (.ok, "Up to date")
    }

    private static func to(_ v: String?) -> String { v.map { " to \($0)" } ?? "" }
}
