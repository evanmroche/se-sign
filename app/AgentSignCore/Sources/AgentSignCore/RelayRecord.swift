import Foundation

/// The last error of a relay, as it can be stored. `trouble` gives its kind.
public struct RelayFault: Codable, Equatable, Sendable {
    /// As it came, for the details.
    public var text: String
    public var status: Int?
    public var unreachable = false
    public var unsigned = false
    /// When this kind of error came first, with no good answer since then.
    public var since: Date

    public init(_ error: Error, at now: Date) {
        let e = error as? RelayError
        text = ShownText.clean("\(error)", max: 500)
        status = e?.status
        unreachable = e?.unreachable ?? false
        unsigned = e?.unsigned ?? false
        since = now
    }

    public func trouble(relay: String) -> RelayTrouble {
        var e = RelayError(text, status: status)
        e.unreachable = unreachable
        e.unsigned = unsigned
        return RelayTrouble(e, relay: relay)
    }

    /// The text of a network error changes between tries, so it does not count.
    func sameKind(as o: RelayFault) -> Bool {
        unreachable == o.unreachable && unsigned == o.unsigned && status == o.status && (unreachable || unsigned || text == o.text)
    }
}

/// What a device remembers about a relay, next to the pairing. Every field can be unknown.
public struct RelayRecord: Codable, Equatable, Sendable {
    /// The last signed answer, also an error.
    public var lastAnswer: Date?
    /// Why the last call failed. Nil after a good one.
    public var fault: RelayFault?
    /// The key list that the relay took last: name to authorized_keys line.
    public var sentKeys: [String: String]?
    /// The key that it did not take, because another device there has one with that name. Only on the Mac.
    public var heldKey: String?
    /// Since when the relay lacks the push address that it should have. Only on the iPhone.
    public var addressMissing: Date?
    /// Since when the relay lacks the key list of now. Only on the iPhone.
    public var keysMissing: Date?
    /// When the first request came. Nil: no program ever asked, so the agent is perhaps not connected. Only on the iPhone.
    public var firstRequest: Date?

    public init(lastAnswer: Date? = nil, fault: RelayFault? = nil, sentKeys: [String: String]? = nil,
                addressMissing: Date? = nil, keysMissing: Date? = nil) {
        self.lastAnswer = lastAnswer
        self.fault = fault
        self.sentKeys = sentKeys
        self.addressMissing = addressMissing
        self.keysMissing = keysMissing
    }

    /// How old the stored time of the last answer may get while the relay answers.
    static let saveEvery: TimeInterval = 60

    mutating func answered(at now: Date) {
        lastAnswer = now
        fault = nil
    }

    /// A canceled call says nothing about the relay.
    mutating func failed(_ error: Error, at now: Date) {
        if error is CancellationError { return }
        let new = RelayFault(error, at: now)
        if error is RelayError, !new.unreachable, !new.unsigned { lastAnswer = now }
        if let old = fault, old.sameKind(as: new) { return }
        fault = new
    }

    /// False when only the time of the last answer moved a little: a poll must not write each time.
    func isNews(after old: RelayRecord) -> Bool {
        if fault != old.fault || addressMissing != old.addressMissing || keysMissing != old.keysMissing || firstRequest != old.firstRequest { return true }
        guard let now = lastAnswer else { return old.lastAnswer != nil }
        return old.lastAnswer.map { abs(now.timeIntervalSince($0)) >= Self.saveEvery } ?? true
    }

    /// The keys that the relay does not have as they are now. Nil: not known.
    public func unsentKeys(_ keys: [String: String]) -> [String]? {
        sentKeys.map { sent in keys.filter { sent[$0.key] != $0.value }.keys.sorted() }
    }
}

/// Why a pairing did not work. Both apps have the same reasons.
public enum PairTrouble: Equatable, Sendable {
    case badLink
    /// Another paired relay has this name.
    case nameTaken(relay: String, rk: String)
    /// Another device on the relay has the name of this one.
    case deviceTaken
    case badDeviceName
    /// The link was used, or it is too old.
    case oldLink
    case notReached
    case wrongRelay
    /// The relay has as many devices as it takes.
    case full
    case keyHeld(String)
    case cannotSave
    /// Something on the way may have paired its own keys. Every device must go from the relay.
    case notConfirmed
    case noKeys
    case relay(RelayTrouble)
    /// This device could not do its part. The raw text.
    case other(String)

    public init(_ error: Error, relay: String) {
        guard var e = error as? RelayError else { self = .other(ShownText.oneLine("\(error)")); return }
        // `RelayClient.pair` adds what the owner must look at.
        if let r = e.description.range(of: ". Before you try again, ") { e.description = String(e.description[..<r.lowerBound]) }
        let text = e.description
        if text.hasPrefix("\(relay) did not confirm the keys that this device sent") { self = .notConfirmed; return }
        switch RelayTrouble(e, relay: relay) {
        case .notReached: self = .notReached
        case .wrongSigner: self = .wrongRelay
        case .cannotSave: self = .cannotSave
        case .keyHeld(let k): self = .keyHeld(k)
        case .other where text == "bad pairing code": self = .oldLink
        case .other where text.hasPrefix("the relay holds ") && text.hasSuffix(" devices already"): self = .full
        case .other where text.hasPrefix("device name ") && text.contains(" is taken by another device"): self = .deviceTaken
        case let t: self = .relay(t)
        }
    }
}

public struct PairError: Error, Equatable, CustomStringConvertible {
    public var trouble: PairTrouble
    /// The technical text, for the command line and the details.
    public var description: String

    public init(_ trouble: PairTrouble, _ description: String) {
        self.trouble = trouble
        self.description = description
    }
}

/// The name of this device on the relays.
public enum DeviceName {
    public static let maxLength = 64

    /// The name as it is stored, or nil when it is empty, too long, or has hidden characters.
    public static func typed(_ text: String) -> String? {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // The relay takes at most 200 bytes.
        guard (1...maxLength).contains(name.count), name.utf8.count <= 200, !name.contains(where: \.isNewline), !ShownText.hasHidden(name) else { return nil }
        return name
    }

    static let refusal = "The name of this device must have 1 to \(maxLength) characters that show."

    /// The command that removes a device on the relay's machine.
    public static func unpairCommand(_ device: String) -> String {
        "sudo agent-sign unpair '\(device.replacingOccurrences(of: "'", with: "'\\''"))'"
    }
}
