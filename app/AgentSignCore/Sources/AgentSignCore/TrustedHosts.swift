import Foundation

/// The host keys that the owner trusts, by fingerprint. The names are in a map of their own, which
/// every version of the app reads and writes. The facts are beside it. So an older app keeps its
/// pins, and a pin from an older app has a name and no facts.
public struct TrustedHosts: Equatable, Sendable {
    struct Fact: Codable, Equatable, Sendable {
        /// The name that the facts are about. An older app changes only the name map.
        var name: String
        var trusted: Date?
        var relay: String?
        var namedHostKey: Bool?
    }

    public private(set) var names: [String: String]
    private(set) var facts: [String: Fact]

    public init(names: [String: String] = [:]) { self.init(names: names, facts: [:]) }

    init(names: [String: String] = [:], facts: [String: Fact]) {
        self.names = names
        self.facts = facts.filter { names[$0.key] != nil }
    }

    /// The facts of every trusted key, by fingerprint.
    public var info: [String: PinInfo] {
        facts.reduce(into: [:]) { out, f in
            let same = f.value.name == names[f.key]
            // What a server did belongs to its key, whatever the name.
            out[f.key] = PinInfo(trusted: same ? f.value.trusted : nil, relay: same ? f.value.relay : nil, namedHostKey: f.value.namedHostKey)
        }
    }

    /// `relay`: the relay whose request the owner looked at, if any.
    public mutating func trust(_ fingerprint: String, as name: String, relay: String? = nil, at now: Date = Date()) {
        names[fingerprint] = name
        facts[fingerprint] = Fact(name: name, trusted: now, relay: relay, namedHostKey: facts[fingerprint]?.namedHostKey)
    }

    public mutating func rename(_ fingerprints: [String], to name: String) {
        let old = info
        for fp in fingerprints where names[fp] != nil {
            names[fp] = name
            let i = old[fp]
            facts[fp] = Fact(name: name, trusted: i?.trusted, relay: i?.relay, namedHostKey: i?.namedHostKey)
        }
    }

    public mutating func remove(_ fingerprints: [String]) {
        for fp in fingerprints {
            names[fp] = nil
            facts[fp] = nil
        }
    }

    /// Remembers that logins to this host name its key: a later one that does not is unusual.
    mutating func noteNamed(_ fingerprint: String) {
        guard let name = names[fingerprint] else { return }
        facts[fingerprint, default: Fact(name: name)].namedHostKey = true
    }

    /// Takes a whole new name map. A new key, or a new name, is trusted now.
    mutating func setNames(_ new: [String: String], at now: Date = Date()) {
        remove(names.keys.filter { new[$0] == nil })
        for (fp, name) in new where names[fp] != name { trust(fp, as: name, at: now) }
    }

    /// The other trusted keys with this name. A second host under it looks the same on a card.
    public func others(named name: String, than fingerprint: String) -> [String] {
        names.filter { $0.key != fingerprint && HostName.same($0.value, name) }.keys.sorted()
    }

    /// A name that the owner typed, as it is stored.
    public static func typedName(_ text: String) throws -> String {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard HostName.isValid(name) else {
            throw DeskKeyRules.Refusal("Use letters, digits, dot, dash and underscore only, at most \(HostName.maxLength) characters.")
        }
        return name
    }

    /// True for "SHA256:" and the 32 bytes of a hash, as ssh-keygen shows them.
    public static func isFingerprint(_ s: String) -> Bool {
        s.hasPrefix("SHA256:") && Data(base64Encoded: String(s.dropFirst("SHA256:".count)) + "=")?.count == 32
    }
}

extension Review {
    /// The trusted host key that this login names, when that is news. Only after every check passed.
    var newlyNamedHost: String? {
        guard status == .approvable, case .login(let f)? = facts, case .trusted = f.host, f.namesHostKey, f.pin?.namedHostKey != true else { return nil }
        return f.fingerprint
    }
}
