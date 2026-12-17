import Foundation

/// A git remote URL, as the card shows it: host and path, with no scheme, user, port 22, or
/// ".git". Pure, so the tests run on every platform.
///
/// - `git@github.com:acme/widgets.git` and `https://github.com/acme/widgets` both read
///   `github.com/acme/widgets`.
/// - `ssh://git@host.example:2222/a/b.git` reads `host.example:2222/a/b`.
/// - A local path (`/srv/git/w.git`, `file:///srv/git/w`) reads as the path, `/srv/git/w`.
public enum GitRemote {
    /// The longest remote the card shows. The relay drops longer ones too.
    static let maxLength = 512

    /// The remote as the card shows it, or nil when there is nothing to show: an empty value,
    /// one that is too long, or one with control or format characters (a bidi override could
    /// make it read as another URL).
    public static func display(_ raw: String) -> String? {
        let url = raw.trimmingCharacters(in: .whitespaces)
        guard !url.isEmpty, url.utf8.count <= maxLength,
              !url.unicodeScalars.contains(where: { GitSignatureCheck.hidden($0) || $0 == "\n" || $0 == "\t" })
        else { return nil }
        let shown: String
        if let sep = url.range(of: "://") {
            let scheme = url[..<sep.lowerBound].lowercased()
            let rest = url[sep.upperBound...]
            if scheme == "file" {
                shown = String(rest)
            } else {
                let slash = rest.firstIndex(of: "/") ?? rest.endIndex
                shown = host(rest[..<slash], scheme: scheme) + String(rest[slash...])
            }
        } else if let colon = url.firstIndex(of: ":"), colon > url.startIndex,
                  url.firstIndex(of: "/").map({ colon < $0 }) ?? true {
            // The scp-like form, [user@]host:path.
            let path = url[url.index(after: colon)...].drop { $0 == "/" }
            shown = host(url[..<colon], scheme: "ssh") + "/" + String(path)
        } else {
            shown = url
        }
        let clean = trimmed(stripQuery(shown))
        return clean.isEmpty ? nil : clean
    }

    /// The host of an authority, without the user, and without the port when it is the
    /// scheme's default.
    static func host(_ authority: Substring, scheme: String) -> String {
        var h = authority
        if let at = h.lastIndex(of: "@") { h = h[h.index(after: at)...] }
        let defaults = ["ssh": "22", "git+ssh": "22", "ssh+git": "22", "https": "443", "http": "80", "git": "9418"]
        if let port = defaults[scheme], h.hasSuffix(":" + port) { h = h.dropLast(port.count + 1) }
        return h.lowercased()
    }

    /// The URL without its query and fragment.
    static func stripQuery(_ s: String) -> Substring {
        s[..<(s.firstIndex { $0 == "?" || $0 == "#" } ?? s.endIndex)]
    }

    /// The path without trailing slashes and without ".git".
    static func trimmed(_ s: Substring) -> String {
        var t = s
        while t.count > 1, t.hasSuffix("/") { t = t.dropLast() }
        if t.hasSuffix(".git"), t.count > 4 { t = t.dropLast(4) }
        while t.count > 1, t.hasSuffix("/") { t = t.dropLast() }
        return String(t)
    }
}
