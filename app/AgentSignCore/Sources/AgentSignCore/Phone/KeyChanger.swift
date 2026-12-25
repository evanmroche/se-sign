import Foundation

/// Makes, deletes and replaces the keys of the iPhone, one change at a time. Every step that destroys a
/// key needs what the owner typed, and then Face ID or the passcode.
@MainActor
public final class KeyChanger {
    /// The keychain and the owner check, so that a test needs none of them.
    public struct Services {
        public var health: () throws -> PhoneKeys = Keys.health
        public var create: (PhoneKey, _ replacing: Bool) throws -> Void = { try Keys.create($0, replacing: $1) }
        public var delete: (PhoneKey) -> Bool = { Keys.delete($0) && !Keys.exists($0) }
        public var confirmOwner: (String) async throws -> Void = { try await Keys.confirmOwner(reason: $0) }
        /// The names of the paired relays.
        public var relays: () -> [String] = { Store.relays.map(\.name) }

        public init() {}
    }

    public enum Outcome: Equatable {
        case made([PhoneKey])
        case deleted
        case replaced(KeyRules.Replacement)
        /// The owner canceled Face ID.
        case canceled
        /// The text under the field.
        case refused(String)
        case failed(Words)

        /// The text for a sheet that stays open. Nil: it can close, or the owner canceled Face ID.
        public var problem: String? {
            switch self {
            case .refused(let why): return why
            case .failed(let w): return [w.fact, w.sentence].compactMap { $0 }.joined(separator: ". ")
            case .made, .deleted, .replaced, .canceled: return nil
            }
        }

        /// True when the relays need a new key list.
        public var changedKeys: Bool {
            switch self {
            case .made, .deleted: return true
            case .replaced(let r): return !r.replaced.isEmpty
            case .canceled, .refused, .failed: return false
            }
        }
    }

    private let services: Services
    private var isBusy = false

    public init(_ services: Services = Services()) { self.services = services }

    private func alone(_ work: () async throws -> Outcome) async -> Outcome {
        guard !isBusy else { return .failed(CardText.Keys.anotherChange) }
        isBusy = true
        defer { isBusy = false }
        do { return try await work() } catch { return .failed(CardText.Keys.notMade(PhoneText.sentence("\(error)"))) }
    }

    /// The first keys, or those that are missing. A key that the owner deleted does not come back.
    public func makeMissing() async -> Outcome {
        await alone {
            let now = try services.health()
            let wanted = (now.transport == nil ? [.transport] : []) + (now.signing.isEmpty ? PhoneKey.defaults : [])
            for k in wanted {
                try services.create(k, false)
                Store.log(.madeKey, k.raw)
            }
            return .made(wanted)
        }
    }

    public func make(kind: KeyKind, label: String) async -> Outcome {
        await alone {
            let name = KeyRules.newName(kind: kind, label: label, existing: try services.health().signing.map(\.key.raw))
            guard let raw = name.name, let key = PhoneKey(name: raw) else { return .refused(name.text) }
            try services.create(key, false)
            Store.log(.madeKey, raw)
            return .made([key])
        }
    }

    public func delete(_ k: PhoneKey, typed: String) async -> Outcome {
        guard KeyNames.confirmationMatches(typed: typed, name: k.raw) else { return .refused("Type \(k.raw) to delete it") }
        return await alone {
            do {
                if let why = try refusal(k) { return .refused(why) }
                if let stop = await ask("Delete the key \(k.raw)") { return stop }
                // The keys may have changed while Face ID was showing.
                if let why = try refusal(k) { return .refused(why) }
            } catch {
                return .failed(CardText.Keys.notDeleted(k.raw, PhoneText.sentence("\(error)")))
            }
            guard services.delete(k) else { return .failed(CardText.Keys.notDeleted(k.raw, "The keychain did not delete it.")) }
            Store.forgetKeyState(k.raw)
            Store.log(.deletedKey, k.raw)
            return .deleted
        }
    }

    private func refusal(_ k: PhoneKey) throws -> String? {
        KeyRules.deleteRefusal(k, signing: try services.health().signing.map(\.key.raw), relays: services.relays())
    }

    /// Replaces every signing key with a new one of the same name. `only`: the keys that failed the last
    /// time. The connection key stays, so the relays still know this iPhone.
    public func replaceAll(only: [PhoneKey]? = nil, typed: String) async -> Outcome {
        guard KeyNames.confirmationMatches(typed: typed.lowercased(), name: KeyRules.replaceWord) else {
            return .refused("Type \(KeyRules.replaceWord) to go on")
        }
        return await alone {
            if let stop = await ask("Replace the keys of this iPhone") { return stop }
            let now = try services.health()
            let keys = now.signing.map(\.key).filter { only?.contains($0) ?? true }
            var result = KeyRules.replace(keys) { try services.create($0, true) }
            let dead = now.signing.filter(\.isDead).map(\.key)
            for i in result.failed.indices { result.failed[i].wasDead = dead.contains(result.failed[i].key) }
            if !result.replaced.isEmpty {
                if result.failed.isEmpty, only == nil { Store.log(.replacedKeys) } else { for k in result.replaced { Store.log(.madeKey, k) } }
            }
            return .replaced(result)
        }
    }

    /// Nil: the owner said yes.
    private func ask(_ reason: String) async -> Outcome? {
        do {
            try await services.confirmOwner(reason)
            return nil
        } catch {
            return (error as? KeyError)?.canceled == true ? .canceled : .failed(CardText.Keys.ownerCheckFailed)
        }
    }
}
