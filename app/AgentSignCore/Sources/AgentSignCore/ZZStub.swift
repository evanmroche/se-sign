import Foundation

// STUB. Delete this file when the relay client has the same names (`ReleaseVersion`, `RelayStatus`,
// and the calls below).

public struct ReleaseVersion: Equatable, Codable, Sendable {
    public var release: String
    public var commit: String?

    public init?(_ text: String) {
        let parts = text.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard text.utf8.count <= 80, parts.count == 2, !parts[0].isEmpty,
              parts[1] == "dev" || (parts[1].count == 40 && parts[1].allSatisfy { "0123456789abcdef".contains($0) }) else { return nil }
        release = parts[0]
        commit = parts[1] == "dev" ? nil : parts[1]
    }

    public var text: String { "\(release)+\(commit ?? "dev")" }
}

public struct RelayStatus: Decodable, Sendable {
    public struct Update: Decodable, Sendable, Equatable {
        public var mode: String
        public var state: String
        public var target: String?
        public var error: String?
        public var checked: Int?
    }

    public struct Device: Decodable, Sendable, Equatable {
        public var device: String
        public var version: String?
        public var seen: Int?
    }

    public var version: String
    public var commit: String
    public var os: String
    public var started: Int?
    public var protocolNumber: Int
    public var update: Update
    public var devices: [Device]
    /// How many requests wait on the relay, for any device. nil: the relay does not say. The relay
    /// does not send it yet, and the relay client needs this field too.
    public var pending: Int?

    enum CodingKeys: String, CodingKey { case version, commit, os, started, protocolNumber = "protocol", update, devices, pending }
}

extension RelayClient {
    public static var appVersion = "0.0.0+dev"

    public func status() async throws -> RelayStatus { throw RelayError("not in this build", status: 404) }
    public func requestUpdate() async throws -> RelayStatus.Update { throw RelayError("not in this build", status: 404) }
}
