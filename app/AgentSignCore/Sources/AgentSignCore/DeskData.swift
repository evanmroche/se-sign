import Foundation

/// The last update that brought every part to one release.
public struct UpdateDone: Codable, Equatable, Sendable {
    /// The release that every part is on.
    public var commit: String
    /// The version of each part then, by its ID.
    public var versions: [String: String]
    /// Nil: every part was on its release when this desk looked first.
    public var at: Date?
    /// How many parts the update changed.
    public var changed: Int

    public init(commit: String, versions: [String: String], at: Date? = nil, changed: Int = 0) {
        self.commit = commit
        self.versions = versions
        self.at = at
        self.changed = changed
    }

    /// The record after every part reached `commit`. Another release with a new version of at least
    /// one part is an update that is done now.
    public static func next(after old: UpdateDone?, commit: String, versions: [String: String], now: Date) -> UpdateDone {
        guard let old else { return UpdateDone(commit: commit, versions: versions) }
        var new = UpdateDone(commit: commit, versions: versions, at: old.at, changed: old.changed)
        let changed = versions.filter { v in old.versions[v.key].map { $0 != v.value } ?? false }.count
        if old.commit != commit, changed > 0 { (new.at, new.changed) = (now, changed) }
        return new
    }
}

/// What the desk remembers between two starts, in desk-state.json. All of it can be lost with no
/// harm: a part that cannot be read is empty.
public struct DeskData: Codable, Equatable, Sendable {
    /// By rk.
    public var relays: [String: RelayRecord] = [:]
    public var access: [OpenAccess] = []
    public var update: UpdateDone?

    public init() {}

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        relays = (try? c.decode([String: RelayRecord].self, forKey: .relays)) ?? [:]
        access = (try? c.decode([OpenAccess].self, forKey: .access)) ?? []
        update = try? c.decode(UpdateDone.self, forKey: .update)
    }
}
